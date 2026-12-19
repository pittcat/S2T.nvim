local support = dofile("tests/support.lua")
support.configure({ output = { cmux = { enabled = true, dispatch_timeout_ms = 200 } } })

local codex = require("s2t.output.codex")

support.eq(codex.probed_version, "0.179.0", "codex probed version updated")
support.eq(codex.supported, false, "codex remains explicitly blocked")
support.eq(codex.fill_supported, false, "codex fill blocked")
support.eq(codex.submit_supported, false, "codex submit blocked")
support.eq(codex.send_only_supported, false, "codex send-only not enabled without R5 decision")
support.truthy(tostring(codex.reason):find("0.179.0", 1, true) ~= nil, "reason names verified version")
support.truthy(tostring(codex.reason):find("argv", 1, true) ~= nil, "reason mentions process-arg leakage risk")

-- Version/mapping decision table: every verified version stays blocked; missing
-- version/mapping is refused separately.
local v179 = codex.version_capabilities("0.179.0", { thread_mapping = true })
support.eq(v179.supported, false, "0.179.0 unsupported")
support.eq(v179.fill, false, "0.179.0 fill false")
support.eq(v179.submit, false, "0.179.0 submit false")
support.eq(v179.send_only, false, "0.179.0 send-only false")
support.eq(v179.code, "unsupported_channel", "0.179.0 unsupported code")
support.truthy(tostring(v179.reason):find("draft", 1, true) ~= nil, "0.179.0 reason explains draft guard")

local v_unknown = codex.version_capabilities("9.9.9", { thread_mapping = true })
support.eq(v_unknown.supported, false, "unknown version unsupported")
support.eq(v_unknown.code, "version_unverified", "unknown version code")
local v_missing = codex.version_capabilities("0.179.0", { thread_mapping = false })
support.eq(v_missing.supported, false, "missing mapping unsupported")
support.eq(v_missing.code, "missing_thread_mapping", "missing mapping code")
local v_nil = codex.version_capabilities(nil, { thread_mapping = true })
support.eq(v_nil.code, "version_unknown", "missing version code")

-- Both actions fail definitively without invoking any process or leaking body.
local calls = 0
local orig_system = vim.system
vim.system = function(...)
  calls = calls + 1
  return orig_system(...)
end
local function request(action, extra)
  local done, result = false, nil
  local req = {
    request_id = "codex-req-1",
    target_version = 7,
    action = action,
    text = "CODEX-SECRET-BODY-4827\nsecond line",
    target = { agent = "codex", surface_id = "codex-surface", workspace_id = "codex-ws", session_id = "pid:999" },
  }
  for k, v in pairs(extra or {}) do
    req[k] = v
  end
  codex.request(req, function(res)
    done, result = true, res
  end)
  support.wait(function() return done end, 1000)
  return result
end

for _, action in ipairs({ "fill", "submit" }) do
  local res = request(action)
  support.eq(res.ok, false, action .. " refused")
  support.eq(res.status, "failed", action .. " failed status")
  support.eq(res.definite, true, action .. " definite failure")
  support.eq(res.code, "unsupported_channel", action .. " unsupported_channel code")
  support.eq(res.action, action, action .. " echoes action")
  support.eq(res.request_id, "codex-req-1", action .. " echoes request_id")
  support.eq(res.target_version, 7, action .. " echoes target_version")
  support.eq(tostring(res.message or ""):find("CODEX-SECRET-BODY", 1, true), nil,
    action .. " does not echo or log body text")
  support.eq(tostring(res.reason or ""):find("CODEX-SECRET-BODY", 1, true), nil,
    action .. " reason has no leaked body")
end
-- Send-only flag / options never unlock Codex actions.
local res_send_only = request("submit", { send_only = true, acknowledge_send_only = true })
support.eq(res_send_only.ok, false, "send-only request cannot bypass refusal")
support.eq(res_send_only.code, "unsupported_channel", "send-only refusal code")
support.eq(calls, 0, "no process spawned for refused Codex requests")
vim.system = orig_system

-- Discovery never calls queue and never reads process argv for text; it only maps
-- live PIDs through cmux env.
local ps_args = {}
local orig_system2 = vim.system
vim.system = function(cmd, ...)
  table.insert(ps_args, cmd)
  if cmd[1] == "ps" and cmd[2] == "-axww" then
    return {
      wait = function()
        return { code = 0, stdout = "12345 /usr/local/bin/codex --no-alt-screen\n", stderr = "" }
      end,
    }
  elseif cmd[1] == "ps" then
    return {
      wait = function()
        return {
          code = 0,
          stdout = "CMUX_SURFACE_ID=s-codex CMUX_WORKSPACE_ID=w-codex CODEX_HOME=/tmp/codex-test\n",
          stderr = "",
        }
      end,
    }
  end
  return orig_system2(cmd, ...)
end
local discovered = codex.discover_sessions({ codex_home = "/tmp/codex-test" })
vim.system = orig_system2
support.eq(discovered.ok, true, "codex discovery ok")
support.eq(#discovered.sessions, 1, "codex discovery maps one live pid")
support.eq(discovered.sessions[1].session_id, "pid:12345", "codex session id is pid identity")
support.eq(discovered.sessions[1].surface_id, "s-codex", "codex maps surface env")
local env_ps_checked = false
for _, cmd in ipairs(ps_args) do
  for _, arg in ipairs(cmd) do
    support.truthy(not tostring(arg):find("queue", 1, true), "no queue command invoked during discovery")
  end
  if cmd[1] == "ps" and cmd[2] ~= "-axww" then
    env_ps_checked = true
    if vim.fn.has("mac") == 1 then
      support.eq(cmd[2], "-E", "macOS env lookup uses ps -E")
      support.eq(cmd[3], "-ww", "macOS env lookup uses wide output")
    end
  end
end
support.truthy(env_ps_checked, "env discovery ps command observed")

print("PASS codex adapter integration suite")
