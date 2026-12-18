local support = dofile("tests/support.lua")
support.configure({
  output = { cmux = { enabled = false, dispatch_timeout_ms = 1500 } },
})

local dispatch = require("s2t.output.dispatch")
local claude = require("s2t.output.claude")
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
local state = vim.json.decode(table.concat(vim.fn.readfile(state_file), "\n"))
support.eq(state.port, 49876, "setup state port")
support.truthy(type(state.bootstrap_token) == "string" and #state.bootstrap_token >= 32, "bootstrap token generated")
support.truthy(type(state.control_token) == "string" and #state.control_token >= 32, "control token generated")
local js = table.concat(vim.fn.readfile(plugin_dir .. "/hooks/receiver.js"), "\n")
support.truthy(js:find("__S2T_HUB_URL__", 1, true) == nil, "url placeholder replaced")
support.truthy(js:find("__S2T_BOOTSTRAP_TOKEN__", 1, true) == nil, "token placeholder replaced")
support.truthy(js:find(state.url, 1, true) ~= nil, "rendered hub url")
support.truthy(js:find(state.bootstrap_token, 1, true) ~= nil, "rendered bootstrap token")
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

local port
local active_handler = nil
local last_request = nil
local server = uv.new_tcp()
assert(server:bind("127.0.0.1", 0))
local bound_addr = server:getsockname()
port = bound_addr.port
assert(server:listen(16, function(err)
  if err then
    return
  end
  local client = uv.new_tcp()
  server:accept(client)
  local buf = ""
  client:read_start(function(read_err, chunk)
    if read_err or not chunk then
      return
    end
    buf = buf .. chunk
    local head_end = buf:find("\r\n\r\n", 1, true)
    if not head_end then
      return
    end
    local head = buf:sub(1, head_end - 1)
    local body = buf:sub(head_end + 4)
    local length = tonumber(head:match("[Cc]ontent%-[Ll]ength:%s*(%d+)")) or 0
    if #body < length then
      return
    end
    local req = {
      head = head,
      body = body:sub(1, length),
      token = head:match("X%-S2T%-Control%-Token:%s*([^\r\n]+)"),
    }
    local ok, decoded = pcall(vim.json.decode, req.body)
    req.json = ok and decoded or nil
    last_request = req
    if active_handler then
      active_handler(client, req)
    else
      client:close()
    end
  end)
end))

local cfg = vim.json.decode(table.concat(vim.fn.readfile(state_file), "\n"))
vim.fn.writefile(vim.split(vim.json.encode({
  port = port,
  url = "http://127.0.0.1:" .. tostring(port),
  bootstrap_token = cfg.bootstrap_token,
  control_token = "ctrl-secret-token",
}), "\n"), state_file)
support.configure({
  output = {
    cmux = {
      enabled = false,
      dispatch_timeout_ms = 1500,
      claude_receiver = { state_file = state_file },
    },
  },
})

local function send_request(handler)
  active_handler = handler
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

-- 2) Successful adapter request: raw HTTP uses loopback header/body, no shell args.
local receipt_req = {}
local res, sent_text = send_request(function(client, req)
  receipt_req = req
  local body = vim.json.encode({
    ok = true,
    status = "filled",
    definite = true,
    request_id = req.json.request_id,
    target_version = req.json.target_version,
    action = req.json.action,
  })
  client:write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: "
    .. tostring(#body) .. "\r\nConnection: close\r\n\r\n" .. body)
  client:close()
end)
support.eq(res.ok, true, "adapter success ok")
support.eq(res.status, "filled", "adapter success status")
support.eq(res.definite, true, "adapter success definite")
support.eq(receipt_req.token, "ctrl-secret-token", "control token header sent")
support.eq(receipt_req.json.action, "fill", "request action encoded")
support.eq(receipt_req.json.text, sent_text, "request text preserved exactly")
support.eq(receipt_req.json.target.session_id, "sess-1", "target session id sent")
support.eq(receipt_req.json.target.surface_id, "surf-1", "target surface id sent")
support.eq(receipt_req.json.target_version, 7, "target version sent")
support.truthy(type(receipt_req.json.request_id) == "string" and receipt_req.json.request_id ~= "", "request id sent")

-- 3) Hub auth rejection is a definite failure (no write).
local res_auth = send_request(function(client)
  local body = vim.json.encode({ ok = false, error = "control_auth_failed" })
  client:write("HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: "
    .. tostring(#body) .. "\r\nConnection: close\r\n\r\n" .. body)
  client:close()
end)
support.eq(res_auth.ok, false, "auth rejection not ok")
support.eq(res_auth.status, "failed", "auth rejection status")
support.eq(res_auth.definite, true, "auth rejection definite")
support.eq(res_auth.code, "receiver_auth_failed", "auth rejection code")

-- 4) Connection dropped after request write: unknown receipt_lost, never definite failure.
local res_lost = send_request(function(client, req)
  -- Drop the connection without any response after the request was fully read.
  client:close()
end)
support.eq(res_lost.ok, false, "lost receipt not ok")
support.eq(res_lost.status, "unknown", "lost receipt status unknown")
support.eq(res_lost.definite, false, "lost receipt not definite")
support.eq(res_lost.code, "receipt_lost", "lost receipt code")

-- 5) Connection refused when hub is stopped: definite failure, no write.
server:close()
local res_down = send_request(function() end)
support.eq(res_down.ok, false, "hub down not ok")
support.eq(res_down.status, "failed", "hub down status")
support.eq(res_down.definite, true, "hub down definite")
support.eq(res_down.code, "hub_unavailable", "hub down code")
support.eq(claude.supported, true, "claude supported")
support.eq(claude.fill_supported, true, "claude fill supported")
support.eq(claude.submit_supported, true, "claude submit supported")
print("PASS claude adapter integration suite")
