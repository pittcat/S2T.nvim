local support = dofile("tests/support.lua")
support.configure({
  output = { cmux = { enabled = false, dispatch_timeout_ms = 1500 } },
})

local dispatch = require("s2t.output.dispatch")
local claude = require("s2t.output.claude")
local receiver_http = require("s2t.output.receiver_http")
local target_mod = require("s2t.core.target")
local uv = vim.uv or vim.loop

dispatch.reset()
target_mod.reset()

-- 1) Render receiver state + plugin via the setup helper (0600 state, no placeholders).
local setup_root = vim.fn.tempname()
vim.fn.mkdir(setup_root, "p")
local state_file = setup_root .. "/claude-receiver.json"
local plugin_dir = setup_root .. "/plugin"
local proc = vim.system({
  "python3", "lua/s2t/output/claude_receiver_hub.py", "setup",
  "--state-file", state_file, "--plugin-dir", plugin_dir, "--port", "49876",
}, { text = true }):wait()
support.eq(proc.code, 0, "receiver setup exits 0: " .. tostring(proc.stderr))
support.truthy(vim.fn.filereadable(state_file) == 1, "state file written")
support.truthy(vim.fn.filereadable(plugin_dir .. "/hooks/receiver.js") == 1, "receiver.js rendered")
support.truthy(vim.fn.filereadable(plugin_dir .. "/hooks/hooks.json") == 1, "hooks.json rendered")
support.truthy(vim.fn.filereadable(plugin_dir .. "/.claude-plugin/plugin.json") == 1, "plugin.json rendered")
support.truthy(vim.fn.filereadable(plugin_dir .. "/.s2t-install.json") == 1, "install ownership marker rendered")
local state = vim.json.decode(table.concat(vim.fn.readfile(state_file), "\n"))
support.eq(state.port, 49876, "setup state port")
support.eq(state.protocol, 2, "setup state protocol v2")
support.truthy(type(state.instance_id) == "string" and #state.instance_id >= 16, "instance id generated")
support.truthy(type(state.bootstrap_token) == "string" and #state.bootstrap_token >= 32, "bootstrap token generated")
support.truthy(type(state.control_token) == "string" and #state.control_token >= 32, "control token generated")
local js = table.concat(vim.fn.readfile(plugin_dir .. "/hooks/receiver.js"), "\n")
support.truthy(js:find("__S2T_HUB_URL__", 1, true) == nil, "url placeholder replaced")
support.truthy(js:find("__S2T_BOOTSTRAP_TOKEN__", 1, true) == nil, "token placeholder replaced")
support.truthy(js:find("__S2T_TEMPLATE_VERSION__", 1, true) == nil, "template version placeholder replaced")
support.truthy(js:find(state.url, 1, true) ~= nil, "rendered hub url")
support.truthy(js:find(state.bootstrap_token, 1, true) ~= nil, "rendered bootstrap token")
support.truthy(js:find(state.control_token, 1, true) == nil, "control token absent from plugin copy")
local mode = vim.fn.getfperm(state_file)
support.eq(mode, "rw-------", "state file mode 0600")
-- second setup without --rotate preserves tokens
local proc2 = vim.system({
  "python3", "lua/s2t/output/claude_receiver_hub.py", "setup",
  "--state-file", state_file, "--plugin-dir", plugin_dir, "--port", "49876",
}, { text = true }):wait()
support.eq(proc2.code, 0, "second setup exits 0")
local state2 = vim.json.decode(table.concat(vim.fn.readfile(state_file), "\n"))
support.eq(state2.bootstrap_token, state.bootstrap_token, "bootstrap token preserved")
support.eq(state2.control_token, state.control_token, "control token preserved")
support.eq(state2.instance_id, state.instance_id, "instance id preserved")

-- 2) Fake loopback hub supporting health challenge proof, Expect: 100-continue server proof,
-- and injectable response behavior for the single /request connection.
local CONTROL_TOKEN = "ctrl-secret-token"
local fake = {
  mode = "ok",
  request_events = 0,
  last_request = nil,
  proof_leak_body = false,
  proof_headers = nil,
}

local function parse_headers(raw_head)
  local first, rest = raw_head:match("^([^\r\n]*)\r?\n?(.*)$")
  local method, path = (first or ""):match("^(%u+)%s+(%S+)")
  local headers = {}
  for line in (rest or ""):gmatch("[^\r\n]+") do
    local k, v = line:match("^([^:]+):%s*(.*)$")
    if k then
      headers[k:lower()] = v
    end
  end
  return method, path, headers
end

local function send_http(client, status, body_table)
  local body = vim.json.encode(body_table)
  local text = ({
    [200] = "OK", [401] = "Unauthorized", [400] = "Bad Request",
  })[status] or "Status"
  client:write("HTTP/1.1 " .. tostring(status) .. " " .. text
    .. "\r\nContent-Type: application/json\r\nContent-Length: " .. tostring(#body)
    .. "\r\nX-S2T-Protocol: 2\r\nConnection: close\r\n\r\n" .. body)
  client:close()
end

local function handle_request_body(client, headers, raw)
  fake.request_events = fake.request_events + 1
  local ok_json, body = pcall(vim.json.decode, raw)
  fake.last_request = {
    headers = headers,
    raw = raw,
    json = ok_json and body or nil,
  }
  if fake.mode == "auth_reject" then
    send_http(client, 401, { ok = false, error = "control_auth_failed" })
    return
  end
  if fake.mode == "drop" then
    client:close()
    return
  end
  send_http(client, 200, {
    ok = true,
    status = body.action == "fill" and "filled" or "submitted",
    definite = true,
    request_id = body.request_id,
    target_version = body.target_version,
    action = body.action,
  })
end

local server = uv.new_tcp()
assert(server:bind("127.0.0.1", 0))
local bound_addr = server:getsockname()
local port = bound_addr.port
assert(server:listen(64, function(err)
  if err then
    return
  end
  local client = uv.new_tcp()
  server:accept(client)
  local buf = ""
  local phase = "headers"
  local req_headers = nil
  local content_length = 0
  local function handle_read(read_err, chunk)
    if read_err then
      return
    end
    if not chunk then
      if not client:is_closing() then
        client:close()
      end
      return
    end
    if chunk and chunk ~= "" then
      if phase == "wait_leak" then
        fake.proof_leak_body = true
        return
      end
      buf = buf .. chunk
    end
    if phase == "headers" then
      local head_end = buf:find("\r\n\r\n", 1, true)
      if not head_end then
        return
      end
      local head = buf:sub(1, head_end - 1)
      local rest = buf:sub(head_end + 4)
      local method, path, headers = parse_headers(head)
      if method == "GET" and path and path:find("^/health") then
        local challenge = path:match("challenge=([^&]+)") or ""
        local data = {
          ok = true,
          service = "s2t-claude-receiver",
          protocol = 2,
          version = "2.0.0",
          backend = "python",
          instance_id = "inst-test",
          pid = 12345,
          port = port,
          managed = true,
          draining = false,
          capabilities = { "signed_auth", "long_poll", "drain", "challenge" },
        }
        if challenge ~= "" then
          data.challenge = challenge
          data.proof = receiver_http.proof(CONTROL_TOKEN, challenge)
        end
        send_http(client, 200, data)
        return
      end
      req_headers = headers
      content_length = tonumber(headers["content-length"] or "0") or 0
      if headers["expect"] and headers["expect"]:lower() == "100-continue" then
        local challenge = headers["x-s2t-challenge"] or ""
        local send_proof = fake.mode ~= "no_proof_request" and fake.mode ~= "bad_proof_request"
        local head_out = "HTTP/1.1 100 Continue\r\nX-S2T-Protocol: 2\r\n"
        if send_proof then
          head_out = head_out .. "X-S2T-Challenge: " .. challenge
            .. "\r\nX-S2T-Proof: " .. receiver_http.conn_proof(CONTROL_TOKEN, challenge) .. "\r\n"
        end
        head_out = head_out .. "\r\n"
        client:write(head_out)
        if not send_proof then
          fake.proof_headers = headers
          fake.proof_leak_body = rest ~= ""
          phase = "wait_leak"
          return
        end
        buf = rest
        phase = "body"
      else
        buf = rest
        phase = "body"
      end
    end
    if phase == "body" then
      if #buf >= content_length then
        local raw = buf:sub(1, content_length)
        handle_request_body(client, req_headers or {}, raw)
        phase = "done"
      end
    end
  end
  client:read_start(function(read_err, chunk)
    vim.schedule(function()
      handle_read(read_err, chunk)
    end)
  end)
end))

local cfg = vim.json.decode(table.concat(vim.fn.readfile(state_file), "\n"))
vim.fn.writefile(vim.split(vim.json.encode({
  protocol = 2,
  instance_id = "inst-test",
  port = port,
  url = "http://127.0.0.1:" .. tostring(port),
  bootstrap_token = cfg.bootstrap_token,
  control_token = CONTROL_TOKEN,
}), "\n"), state_file)
uv.fs_chmod(state_file, 384)

support.configure({
  output = {
    cmux = {
      enabled = true,
      dispatch_timeout_ms = 1500,
      claude_receiver = { state_file = state_file, auto_start = false },
    },
  },
})

local function send_request()
  dispatch.reset()
  local target = {
    workspace_id = "ws-1",
    surface_id = "surf-1",
    session_id = "sess-1",
    version = 7,
    agent = "claude",
  }
  local done, result = false, nil
  local text = "填入中文\n第二行 \\n 字面反斜杠\n```code\nblock\n```"
  dispatch.request({ target = target, action = "fill", text = text }, function(r)
    result = r
    done = true
  end)
  support.wait(function() return done end, 5000)
  return result, text
end

-- 3) Successful adapter request: signed auth headers, no long-term secrets on wire,
-- same-connection server proof, exact text/body preserved.
fake.mode = "ok"
local res, sent_text = send_request()
support.eq(res.ok, true, "adapter success ok")
support.eq(res.status, "filled", "adapter success status")
support.eq(res.definite, true, "adapter success definite")
local last = fake.last_request
support.truthy(last ~= nil, "request received")
support.eq(last.headers["x-s2t-role"], "control", "signed control role header")
support.truthy(type(last.headers["x-s2t-nonce"]) == "string" and #last.headers["x-s2t-nonce"] >= 16, "nonce sent")
support.truthy(type(last.headers["x-s2t-ts"]) == "string" and #last.headers["x-s2t-ts"] >= 10, "timestamp sent")
support.truthy(type(last.headers["x-s2t-mac"]) == "string" and #last.headers["x-s2t-mac"] == 64, "mac sent")
support.truthy(last.headers["x-s2t-control-token"] == nil, "no plaintext control token header")
support.truthy(last.raw:find(CONTROL_TOKEN, 1, true) == nil, "control token absent from body")
support.eq(last.json.action, "fill", "request action encoded")
support.eq(last.json.text, sent_text, "request text preserved exactly")
support.eq(last.json.target.session_id, "sess-1", "target session id sent")
support.eq(last.json.target.surface_id, "surf-1", "target surface id sent")
support.eq(last.json.target_version, 7, "target version sent")
support.truthy(type(last.json.request_id) == "string" and last.json.request_id ~= "", "request id sent")
local canonical = table.concat({
  "s2t-receiver-v2", "POST", "/request", "control",
  last.headers["x-s2t-nonce"], last.headers["x-s2t-ts"], vim.fn.sha256(last.raw),
}, "\n")
support.eq(last.headers["x-s2t-mac"], receiver_http.hmac_sha256_hex(CONTROL_TOKEN, canonical),
  "request MAC matches canonical body hash")

-- 4) Hub auth rejection is a definite failure (no successful write claimed).
fake.mode = "auth_reject"
local res_auth = send_request()
support.eq(res_auth.ok, false, "auth rejection not ok")
support.eq(res_auth.status, "failed", "auth rejection status")
support.eq(res_auth.definite, true, "auth rejection definite")
support.eq(res_auth.code, "receiver_auth_failed", "auth rejection code")

-- 5) Connection dropped after request write: unknown receipt_lost, never definite failure.
fake.mode = "drop"
local res_lost = send_request()
support.eq(res_lost.ok, false, "lost receipt not ok")
support.eq(res_lost.status, "unknown", "lost receipt status unknown")
support.eq(res_lost.definite, false, "lost receipt not definite")
support.eq(res_lost.code, "receipt_lost", "lost receipt code")

-- 6) Port owner swapped after a successful health check (server omits 100 proof):
-- client must close without writing the body; replacement sees no text or long-term secret.
fake.mode = "no_proof_request"
fake.last_request = nil
fake.proof_headers = nil
fake.proof_leak_body = false
local res_proof = send_request()
support.eq(res_proof.ok, false, "proof failure not ok")
support.eq(res_proof.status, "failed", "proof failure definite status")
support.eq(res_proof.definite, true, "proof failure definite flag")
support.eq(res_proof.code, "server_proof_failed", "proof failure code")
support.truthy(fake.proof_headers ~= nil, "replacement received request headers before proof")
support.truthy(fake.proof_headers["x-s2t-mac"] ~= nil, "replacement saw signed headers only")
support.eq(fake.proof_leak_body, false, "replacement received no body bytes")
support.truthy(fake.last_request == nil, "replacement never parsed body")
local seen_head = vim.json.encode(fake.proof_headers)
support.truthy(seen_head:find(CONTROL_TOKEN, 1, true) == nil, "replacement saw no control token")

-- 6b) Clearing/rebinding a tab while ensure_ready is pending must not send text.
local receiver_manager = require("s2t.output.receiver_manager")
local orig_ensure_ready = receiver_manager.ensure_ready
local pending_ready_cb = nil
receiver_manager.ensure_ready = function(opts, cb)
  local callback = type(opts) == "function" and opts or cb
  pending_ready_cb = callback
end
dispatch.reset()
target_mod.reset()
local auth_tab = vim.api.nvim_get_current_tabpage()
assert(target_mod.bind(auth_tab, {
  workspace_id = "ws-1",
  surface_id = "surf-revoke",
  agent = "claude",
}))
local auth_snap = assert(target_mod.snapshot(auth_tab))
local revoke_done, revoke_res = false, nil
dispatch.request({
  target = auth_snap,
  action = "fill",
  text = "must not be sent after clear",
  tabpage = auth_tab,
  timeout_ms = 1200,
}, function(r)
  revoke_done, revoke_res = true, r
end)
support.wait(function() return pending_ready_cb ~= nil end, 1000)
local sends_before_clear = fake.request_events
target_mod.clear(auth_tab)
support.wait(function() return revoke_done end, 1000)
support.eq(revoke_res.ok, false, "revoked during ensure_ready not success")
support.eq(revoke_res.status, "unknown", "revoked during ensure_ready unknown status")
support.eq(revoke_res.code, "authorization_revoked", "revoked during ensure_ready code")
pending_ready_cb({ ok = true })
vim.wait(120)
support.eq(fake.request_events, sends_before_clear,
  "no /request sent after tab authorization was revoked during ensure_ready")
receiver_manager.ensure_ready = orig_ensure_ready

-- 7) Connection refused when hub is stopped: definite failure, no write.
server:close()
local res_down = send_request()
support.eq(res_down.ok, false, "hub down not ok")
support.eq(res_down.status, "failed", "hub down status")
support.eq(res_down.definite, true, "hub down definite")
support.eq(res_down.code, "hub_unavailable", "hub down code")
support.eq(claude.supported, true, "claude supported")
support.eq(claude.fill_supported, true, "claude fill supported")
support.eq(claude.submit_supported, true, "claude submit supported")

-- 8) Installed Claude plugin template version status detects stale copies;
-- test-isolated auto refresh is a no-op unless explicitly forced.
local claude_install = require("s2t.core.claude_install")
local st_root = vim.fn.tempname()
local install_path = st_root .. "/cache/s2t-claude-receiver/0.2.0"
local cfg_dir = st_root .. "/claude-config"
vim.fn.mkdir(install_path, "p")
vim.fn.mkdir(cfg_dir .. "/plugins", "p")
vim.fn.mkdir(st_root .. "/marketplace", "p")
support.write_file(install_path .. "/.s2t-install.json", vim.json.encode({
  owned_by = "s2t-claude-receiver",
  template_version = "0.2.0",
  protocol = 2,
}) .. "\n")
support.write_file(cfg_dir .. "/plugins/installed_plugins.json", vim.json.encode({
  plugins = {
    ["s2t-claude-receiver@s2t-local"] = {
      { scope = "user", installPath = install_path, version = "0.2.0" },
    },
  },
}) .. "\n")
local st_settings = {
  claude_config_dir = cfg_dir,
  marketplace_dir = st_root .. "/marketplace",
  state_file = st_root .. "/state.json",
  enabled = true,
}
local claude_st = claude_install.status(st_settings)
support.eq(claude_st.installed, true, "installed Claude plugin detected")
support.eq(claude_st.version, "0.2.0", "installed Claude template version read")
support.eq(claude_st.needs_update, true, "stale Claude plugin detected")
support.eq(claude_st.reason, "plugin_version_stale", "stale Claude plugin reason")
support.write_file(install_path .. "/.s2t-install.json", vim.json.encode({
  owned_by = "s2t-claude-receiver",
  template_version = claude_install.TEMPLATE_VERSION,
  protocol = 2,
}) .. "\n")
local claude_fresh = claude_install.status(st_settings)
support.eq(claude_fresh.needs_update, false, "current Claude plugin is up to date")
local skipped_done, skipped_res = false, nil
claude_install.auto_refresh({ settings = st_settings }, function(r)
  skipped_res = r
  skipped_done = true
end)
support.wait(function() return skipped_done end, 1000)
support.eq(skipped_res.skipped, true, "auto refresh skipped in isolated tests")
support.eq(skipped_res.reason, "test_isolated", "auto refresh isolation reason")
print("PASS claude adapter integration suite")
