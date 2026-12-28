local support = dofile("tests/support.lua")
support.configure({ output = { cmux = { enabled = false, dispatch_timeout_ms = 200 } } })

local dispatch = require("s2t.output.dispatch")
local target_mod = require("s2t.core.target")
local claude = require("s2t.output.claude")
local codex = require("s2t.output.codex")

local function make_transport(handler)
  local t = {
    requests = {},
    pending = {},
    cancelled = {},
    cancel_calls = {},
    count = 0,
  }
  function t.request(req, respond)
    t.count = t.count + 1
    table.insert(t.requests, req)
    t.pending[req.request_id] = { req = req, respond = respond }
    if handler then
      handler(req, respond, t)
    end
  end
  function t.respond(request_id, body)
    local p = assert(t.pending[request_id], "unknown request id " .. tostring(request_id))
    local payload = vim.tbl_extend("force", {}, body or {}, {
      request_id = request_id,
      target_version = p.req.target_version,
      action = p.req.action,
    })
    p.respond(payload)
  end
  function t.cancel(request_id)
    table.insert(t.cancel_calls, request_id)
  end
  return t
end

local function await_request(opts, timeout)
  local done, result = false, nil
  dispatch.request(opts, function(res)
    result = res
    done = true
  end)
  support.wait(function() return done end, timeout or 3000)
  return result
end

local function target(overrides)
  local base = {
    workspace_id = "ws-1",
    surface_id = "surf-1",
    session_id = "sess-1",
    version = 1,
    agent = "claude",
  }
  return vim.tbl_extend("force", base, overrides or {})
end

dispatch.reset()
target_mod.reset()

-- 1. Text validation: empty/whitespace/control rejected, unicode/multiline/quotes/backslash accepted.
for _, case in ipairs({
  { text = "", reason = "empty_text" },
  { text = " \n\t \n", reason = "empty_text" },
  { text = "abc\0def", reason = "invalid_control" },
  { text = "abc\27def", reason = "invalid_control" },
  { text = "line1\r\nline2", reason = "invalid_control" },
  { text = "del\127", reason = "invalid_control" },
  { text = "bell\7", reason = "invalid_control" },
}) do
  local tr = make_transport()
  local res = await_request({
    target = target(),
    action = "submit",
    text = case.text,
    transport = tr,
  })
  support.eq(res.ok, false, "invalid text rejected")
  support.eq(res.code, case.reason, "invalid text code")
  support.eq(res.definite, true, "invalid text definite")
  support.eq(tr.count, 0, "invalid text never sent to transport")
end

local sample = "中文 \"quoted\" \\n literal backslash\n\nsecond line \\\\ end\n---\n```lua\nprint('x')\n```"
local ok_text, code_text = dispatch.validate_text(sample)
support.eq(ok_text, true, "sample valid")
support.eq(code_text, nil, "sample no error code")

-- 2. Request metadata and exact bytes reach transport once.
local tr = make_transport()
local fill_done, fill_res = false, nil
local h = dispatch.request({
  target = target({ version = "rev-7" }),
  action = "fill",
  text = sample,
  transport = tr,
  timeout_ms = 500,
}, function(r) fill_done, fill_res = true, r end)
support.wait(function() return tr.count == 1 end, 500)
support.eq(tr.requests[1].text, sample, "text bytes preserved exactly")
support.eq(tr.requests[1].action, "fill", "request action")
support.eq(tr.requests[1].target_version, "rev-7", "request target version")
support.truthy(type(tr.requests[1].request_id) == "string" and #tr.requests[1].request_id >= 8,
  "request has unique id")
support.eq(tr.requests[1].target.surface_id, "surf-1", "request target id")
tr.respond(h.request_id, { ok = true, status = "ok" })
support.wait(function() return fill_done end, 2000)
support.eq(fill_res.status, "filled", "fill result status")
support.eq(fill_res.definite, true, "fill definite")
support.eq(fill_res.ok, true, "fill ok")

-- Duplicate action handling: out of order receipt with wrong action/version is ignored.
local tr2 = make_transport()
local done2, res2 = false, nil
local h2 = dispatch.request({
  target = target({ version = 8 }),
  action = "submit",
  text = "hello",
  transport = tr2,
  timeout_ms = 80,
}, function(r) done2, res2 = true, r end)
support.wait(function() return tr2.count == 1 end, 500)
-- wrong action
tr2.pending[h2.request_id].respond({
  request_id = h2.request_id,
  target_version = 8,
  action = "fill",
  ok = true,
})
-- wrong version
tr2.pending[h2.request_id].respond({
  request_id = h2.request_id,
  target_version = 9,
  action = "submit",
  ok = true,
})
support.wait(function() return done2 end, 2000)
support.eq(res2.status, "unknown", "mismatched receipts ignored -> timeout unknown")
support.eq(res2.definite, false, "timeout is indefinite")

-- 3. Claude adapter is supported via the local in-session plugin receiver but refuses
-- safely when cmux integration is disabled or no receiver state is configured.
local disabled_res = await_request({
  target = target({ agent = "claude", surface_id = "claude-disabled" }),
  action = "submit",
  text = "hello",
})
support.eq(disabled_res.ok, false, "claude adapter with cmux disabled refused")
support.eq(disabled_res.code, "cmux_disabled", "claude disabled code")
support.eq(disabled_res.definite, true, "claude disabled definite")
support.configure({
  output = {
    cmux = {
      enabled = true,
      dispatch_timeout_ms = 200,
      claude_receiver = { state_file = support.root .. "/missing-receiver-state.json" },
    },
  },
})
local unconfigured_res = await_request({
  target = target({ agent = "claude", surface_id = "claude-unconfigured" }),
  action = "submit",
  text = "hello",
})
support.eq(unconfigured_res.ok, false, "claude adapter without receiver refused")
support.eq(unconfigured_res.code, "receiver_not_configured", "claude unconfigured code")
support.eq(unconfigured_res.definite, true, "claude unconfigured definite")
support.truthy(tostring(unconfigured_res.message or ""):find("安装", 1, true) ~= nil
  or tostring(unconfigured_res.message or ""):find("接收端", 1, true) ~= nil,
  "claude unconfigured reason explains local receiver setup")
support.eq(claude.supported, true, "claude supported via plugin receiver")
support.eq(claude.fill_supported, true, "claude fill supported")
support.eq(claude.submit_supported, true, "claude submit supported")
support.eq(claude.channel, "plugin-function-hooks", "claude channel")

-- During backend switch, ensure_ready rejects new deliveries definitely (no transport send).
local receiver_manager = require("s2t.output.receiver_manager")
local orig_ensure_ready = receiver_manager.ensure_ready
receiver_manager.ensure_ready = function(opts, cb)
  if type(opts) == "function" then cb = opts end
  vim.schedule(function()
    cb({
      ok = false, error = "hub_switching", reason = "hub_switching",
      definite = true, message = "本地接收端正在切换后端或停止，未发送",
    })
  end)
end
local switching_res = await_request({
  target = target({ agent = "claude", surface_id = "claude-switching" }),
  action = "fill",
  text = "blocked during switch",
})
receiver_manager.ensure_ready = orig_ensure_ready
support.eq(switching_res.ok, false, "switch blocks new delivery")
support.eq(switching_res.code, "hub_switching", "switch block code")
support.eq(switching_res.definite, true, "switch block definite")
support.truthy(tostring(switching_res.message or ""):find("切换", 1, true) ~= nil,
  "switch block message explains state")

local codex_res = await_request({
  target = target({ agent = "codex", surface_id = "disabled-codex" }),
  action = "fill",
  text = "hello",
})
support.eq(codex_res.ok, false, "codex adapter disabled")
support.eq(codex_res.code, "unsupported_channel", "codex disabled code")
support.eq(codex_res.definite, true, "codex disabled definite")
support.eq(codex.supported, false, "codex supported false")
support.eq(codex.submit_supported, false, "codex submit false")

local unknown_agent = await_request({
  target = target({ agent = "unknown-agent", surface_id = "disabled-unknown" }),
  action = "submit",
  text = "hello",
})
support.eq(unknown_agent.ok, false, "unknown agent refused")
support.eq(unknown_agent.code, "unsupported_agent", "unknown agent code")

-- 4. Double confirm and cross-tab concurrency: only the first request executes.
local tr3 = make_transport()
local done_a, res_a = false, nil
local done_b, res_b = false, nil
local ha = dispatch.request({
  target = target({ session_id = "sess-dup" }),
  action = "submit",
  text = "first",
  tabpage = 1001,
  transport = tr3,
  timeout_ms = 1000,
}, function(r) done_a, res_a = true, r end)
local hb = dispatch.request({
  target = target({ session_id = "sess-dup" }),
  action = "submit",
  text = "second",
  tabpage = 1002,
  transport = tr3,
  timeout_ms = 1000,
}, function(r) done_b, res_b = true, r end)
support.wait(function() return done_b end, 1000)
support.eq(res_b.ok, false, "second concurrent request rejected")
support.eq(res_b.code, "in_flight", "concurrent rejects in_flight")
support.eq(res_b.definite, false, "in_flight not definite failure")
support.eq(tr3.count, 1, "only first request reached transport")
tr3.respond(ha.request_id, { ok = true })
support.wait(function() return done_a end, 2000)
support.eq(res_a.status, "submitted", "first request succeeded")
support.eq(tr3.count, 1, "first request execution count one")

-- Different targets can proceed independently.
local tr4 = make_transport()
local done_t1, done_t2 = false, false
local h_t1 = dispatch.request({
  target = target({ surface_id = "s1" }), action = "fill", text = "one",
  transport = tr4, timeout_ms = 500,
}, function() done_t1 = true end)
local h_t2 = dispatch.request({
  target = target({ surface_id = "s2" }), action = "fill", text = "two",
  transport = tr4, timeout_ms = 500,
}, function() done_t2 = true end)
support.wait(function() return tr4.count == 2 end, 500)
tr4.respond(h_t1.request_id, { ok = true })
tr4.respond(h_t2.request_id, { ok = true })
support.wait(function() return done_t1 and done_t2 end, 2000)

-- 5. Lost receipt -> unknown, no automatic retry; explicit ack after edit allows new request.
local tr5 = make_transport()
local first = await_request({
  target = target({ surface_id = "lost-1" }),
  action = "submit",
  text = "write once",
  transport = tr5,
  timeout_ms = 60,
})
support.eq(first.status, "unknown", "timeout yields unknown")
support.eq(first.definite, false, "unknown indefinite")
support.eq(tr5.count, 1, "lost receipt sent once")
local locked = await_request({
  target = target({ surface_id = "lost-1" }),
  action = "submit",
  text = "write once",
  transport = tr5,
  timeout_ms = 100,
})
support.eq(locked.ok, false, "retry blocked after unknown")
support.eq(locked.code, "unknown_requires_review", "unknown lock code")
support.eq(tr5.count, 1, "no automatic retry reached transport")
local acked_done, acked_res = false, nil
local h5 = dispatch.request({
  target = target({ surface_id = "lost-1" }),
  action = "submit",
  text = "write once",
  transport = tr5,
  timeout_ms = 500,
  acknowledge_unknown = true,
}, function(r) acked_done, acked_res = true, r end)
support.wait(function() return tr5.count == 2 end, 500)
tr5.respond(h5.request_id, { ok = true })
support.wait(function() return acked_done end, 2000)
support.eq(acked_res.status, "submitted", "acknowledged edit retry submitted")

-- Explicit receipt_lost reply is also unknown.
local tr6 = make_transport(function(req, respond)
  vim.schedule(function()
    respond({
      request_id = req.request_id,
      target_version = req.target_version,
      action = req.action,
      ok = false,
      status = "unknown",
      definite = false,
      code = "receipt_lost",
    })
  end)
end)
local lost = await_request({
  target = target({ surface_id = "lost-2" }),
  action = "fill",
  text = "x",
  transport = tr6,
  timeout_ms = 500,
})
support.eq(lost.status, "unknown", "receipt_lost becomes unknown")
support.eq(lost.code, "receipt_lost", "receipt_lost code")
support.eq(tr6.count, 1, "receipt_lost only one request")

-- 6. Late receipt from timed-out request is ignored while a new request is in flight.
local tr7 = make_transport()
local old_done, old_res = false, nil
local hold = make_transport()
-- Use manual control: first request timeout without response.
local old_id
tr7.request = function(req, respond)
  tr7.count = tr7.count + 1
  tr7.requests[#tr7.requests + 1] = req
  tr7.pending[req.request_id] = { req = req, respond = respond }
  old_id = req.request_id
end
local new_done, new_res = false, nil
local h_old = dispatch.request({
  target = target({ surface_id = "stale-1" }),
  action = "submit",
  text = "old",
  transport = tr7,
  timeout_ms = 50,
}, function(r) old_done, old_res = true, r end)
support.wait(function() return old_done end, 1000)
support.eq(old_res.status, "unknown", "old timed out unknown")
local new_id
tr7.request = function(req, respond)
  tr7.count = tr7.count + 1
  tr7.pending[req.request_id] = { req = req, respond = respond }
  new_id = req.request_id
end
local h_new = dispatch.request({
  target = target({ surface_id = "stale-1" }),
  action = "submit",
  text = "new after edit",
  transport = tr7,
  timeout_ms = 500,
  acknowledge_unknown = true,
}, function(r) new_done, new_res = true, r end)
support.wait(function() return new_id ~= nil end, 500)
-- Deliver old receipt late: must not complete new request.
tr7.pending[old_id].respond({
  request_id = old_id,
  target_version = 1,
  action = "submit",
  ok = true,
})
vim.wait(80)
support.eq(new_done, false, "late old receipt ignored")
tr7.pending[new_id].respond({
  request_id = new_id,
  target_version = 1,
  action = "submit",
  ok = true,
})
support.wait(function() return new_done end, 2000)
support.eq(new_res.status, "submitted", "new request completes with its own receipt")
support.eq(new_res.request_id, new_id, "new result has new request id")

-- 7. Explicit rejection is definite and allows retry without acknowledgement.
local tr8
tr8 = make_transport(function(req, respond)
  vim.schedule(function()
    if tr8 and tr8.rejected then
      respond({
        request_id = req.request_id,
        target_version = req.target_version,
        action = req.action,
        ok = false,
        status = "failed",
        definite = true,
        code = "rejected",
        message = "目标拒绝写入",
      })
    else
      respond({
        request_id = req.request_id,
        target_version = req.target_version,
        action = req.action,
        ok = true,
        status = "ok",
      })
    end
  end)
end)
tr8.rejected = true
local rej = await_request({
  target = target({ surface_id = "rej-1" }),
  action = "fill",
  text = "first try",
  transport = tr8,
  timeout_ms = 500,
})
support.eq(rej.status, "failed", "explicit rejection failed")
support.eq(rej.definite, true, "explicit rejection definite")
support.eq(rej.code, "rejected", "explicit rejection code")
local retry_done, retry_res = false, nil
tr8.rejected = false
local h9 = dispatch.request({
  target = target({ surface_id = "rej-1" }),
  action = "fill",
  text = "corrected try",
  transport = tr8,
  timeout_ms = 500,
}, function(r) retry_done, retry_res = true, r end)
support.wait(function() return retry_done end, 2000)
support.eq(retry_res.status, "filled", "retry after definite reject succeeds")
support.eq(tr8.count, 2, "retry sent second request")

-- 8. Transport exception fails definitively without writing.
local tr_throw = {
  request = function()
    error("boom")
  end,
}
local throw_res = await_request({
  target = target({ surface_id = "throw-1" }),
  action = "submit",
  text = "x",
  transport = tr_throw,
  timeout_ms = 500,
})
support.eq(throw_res.ok, false, "transport throw failed")
support.eq(throw_res.definite, true, "transport throw definite")
support.eq(throw_res.code, "transport_error", "transport throw code")

-- 9. Authorization revocation from clearing binding / revoking tab.
support.configure({ output = { cmux = { enabled = true, dispatch_timeout_ms = 300 } } })
target_mod.reset()
dispatch.reset()
local tab = vim.api.nvim_get_current_tabpage()
local bound = assert(target_mod.bind(tab, {
  workspace_id = "ws-auth",
  surface_id = "surf-auth",
  agent = "claude",
}))
local snap = assert(target_mod.snapshot(tab))
support.truthy(target_mod.is_authorized(tab, snap.auth_id), "snapshot auth active")
target_mod.clear(tab)
local revoked_tr = make_transport()
local revoked_res = await_request({
  target = snap,
  action = "submit",
  text = "should not send",
  tabpage = tab,
  transport = revoked_tr,
  timeout_ms = 300,
})
support.eq(revoked_res.ok, false, "revoked auth rejected")
support.eq(revoked_res.code, "authorization_revoked", "revoked auth code")
support.eq(revoked_res.definite, true, "revoked auth definite")
support.eq(revoked_tr.count, 0, "revoked auth never reached transport")

-- Active request is marked unknown and transport cancelled when binding is cleared.
target_mod.reset()
dispatch.reset()
assert(target_mod.bind(tab, { workspace_id = "ws-auth2", surface_id = "surf-auth2", agent = "claude" }))
local snap2 = assert(target_mod.snapshot(tab))
local tr_active = make_transport()
local active_done, active_res = false, nil
local h_active = dispatch.request({
  target = snap2,
  action = "submit",
  text = "in flight",
  tabpage = tab,
  transport = tr_active,
  timeout_ms = 1000,
}, function(r) active_done, active_res = true, r end)
support.wait(function() return tr_active.count == 1 end, 500)
target_mod.clear(tab)
support.wait(function() return active_done end, 1000)
support.eq(active_res.status, "unknown", "revoked in-flight becomes unknown")
support.eq(active_res.code, "authorization_revoked", "revoked in-flight code")
support.eq(#tr_active.cancel_calls, 1, "transport cancel hook called")
-- Late receipt from revoked request is ignored.
tr_active.pending[h_active.request_id].respond({
  request_id = h_active.request_id,
  target_version = h_active.request.target_version,
  action = "submit",
  ok = true,
})
vim.wait(50)
support.eq(active_done, true, "no duplicate callback after revoke")
support.eq(active_res.status, "unknown", "late receipt does not overwrite unknown")

-- 10. Accepted is a separate status, never success; requires review before retry.
target_mod.reset()
dispatch.reset()
local tr_acc = make_transport()
local acc_done, acc_res = false, nil
local h_acc = dispatch.request({
  target = target({ surface_id = "accepted-1" }),
  action = "fill",
  text = "accepted text",
  transport = tr_acc,
  timeout_ms = 500,
}, function(r) acc_done, acc_res = true, r end)
support.wait(function() return tr_acc.count == 1 end, 500)
tr_acc.respond(h_acc.request_id, {
  receipt = "accepted", ok = true, status = "accepted", definite = false, code = "accepted",
})
support.wait(function() return acc_done end, 1000)
support.eq(acc_res.ok, false, "accepted is not a success result")
support.eq(acc_res.status, "accepted", "accepted status separated")
support.eq(acc_res.definite, false, "accepted indefinite for automatic retry")
support.eq(acc_res.code, "accepted", "accepted code")
local acc_retry = await_request({
  target = target({ surface_id = "accepted-1" }),
  action = "fill",
  text = "accepted text",
  transport = tr_acc,
  timeout_ms = 100,
})
support.eq(acc_retry.ok, false, "accepted retry blocked")
support.eq(acc_retry.code, "accepted_requires_review", "accepted lock code")
support.eq(tr_acc.count, 1, "accepted did not auto-retry transport")
local acc_ack_done, acc_ack_res = false, nil
local h_acc2 = dispatch.request({
  target = target({ surface_id = "accepted-1" }),
  action = "fill",
  text = "accepted text edited",
  transport = tr_acc,
  timeout_ms = 500,
  acknowledge_unknown = true,
}, function(r) acc_ack_done, acc_ack_res = true, r end)
support.wait(function() return tr_acc.count == 2 end, 500)
tr_acc.respond(h_acc2.request_id, { ok = true, status = "filled" })
support.wait(function() return acc_ack_done end, 1000)
support.eq(acc_ack_res.status, "filled", "explicit acknowledge allows retry after accepted")

-- 11. Action capability intersection and non-Claude generation requirement.
local tr_cap = make_transport()
local cap_denied = await_request({
  target = target({ surface_id = "cap-1", agent = "pi", generation = 7,
    actions = { fill = true, submit = false } }),
  action = "submit",
  text = "disabled submit",
  transport = tr_cap,
  timeout_ms = 200,
})
support.eq(cap_denied.ok, false, "disabled action rejected")
support.eq(cap_denied.code, "unsupported_action", "disabled action code")
support.eq(cap_denied.definite, true, "disabled action definite")
support.eq(tr_cap.count, 0, "disabled action never reached transport")
local cap_ok_done, cap_ok_res = false, nil
local h_cap = dispatch.request({
  target = target({ surface_id = "cap-1", agent = "omp", generation = 9,
    actions = { "fill" } }),
  action = "fill",
  text = "allowed fill",
  transport = tr_cap,
  timeout_ms = 500,
}, function(r) cap_ok_done, cap_ok_res = true, r end)
support.wait(function() return tr_cap.count == 1 end, 500)
support.eq(tr_cap.requests[1].target.generation, 9, "generation forwarded to transport")
support.eq(tr_cap.requests[1].target.agent, "omp", "agent forwarded to transport")
tr_cap.respond(h_cap.request_id, { ok = true, status = "filled" })
support.wait(function() return cap_ok_done end, 1000)
support.eq(cap_ok_res.status, "filled", "fill allowed by capability list")
local gen_missing = await_request({
  target = target({ surface_id = "cap-2", agent = "pi", actions = { fill = true } }),
  action = "fill",
  text = "no generation",
  transport = tr_cap,
  timeout_ms = 200,
})
support.eq(gen_missing.ok, false, "missing generation rejected")
support.eq(gen_missing.code, "identity_invalid", "missing generation code")
support.eq(tr_cap.count, 1, "missing generation never reached transport")
support.eq(dispatch.adapter_for({ agent = "pi" }), claude, "pi routes through shared hub adapter")
support.eq(dispatch.adapter_for({ agent = "omp" }), claude, "omp routes through shared hub adapter")

-- 12. Contradictory receipts are definite failures, never false success.
dispatch.reset()
local tr_bad = make_transport()
local bad_done, bad_res = false, nil
local h_bad = dispatch.request({
  target = target({ surface_id = "bad-receipt-1" }),
  action = "fill",
  text = "bad receipt text",
  transport = tr_bad,
  timeout_ms = 500,
}, function(r) bad_done, bad_res = true, r end)
support.wait(function() return tr_bad.count == 1 end, 500)
tr_bad.respond(h_bad.request_id, {
  ok = false, status = "filled", definite = true, code = "draft_present",
})
support.wait(function() return bad_done end, 1000)
support.eq(bad_res.ok, false, "ok=false status=filled is not success")
support.eq(bad_res.status, "failed", "ok=false status=filled becomes failed")
support.eq(bad_res.code, "draft_present", "contradictory rejection code preserved")
support.eq(bad_res.definite, true, "contradictory rejection definite")
local tick_done, tick_res = false, nil
local h_tick = dispatch.request({
  target = target({ surface_id = "bad-receipt-2" }),
  action = "submit",
  text = "ok true failed status",
  transport = tr_bad,
  timeout_ms = 500,
}, function(r) tick_done, tick_res = true, r end)
support.wait(function() return tr_bad.count == 2 end, 500)
tr_bad.respond(h_tick.request_id, { ok = true, status = "failed", definite = true, code = "busy" })
support.wait(function() return tick_done end, 1000)
support.eq(tick_res.ok, false, "ok=true status=failed is not success")
support.eq(tick_res.status, "failed", "ok=true status=failed failure")
support.eq(tick_res.code, "busy", "ok=true status=failed code preserved")

target_mod.reset()
dispatch.reset()
print("PASS dispatch unit suite")

-- 13. U1 tmux/ssh target identity routing: complete target keys, per-host locks, receipt correlation.
local function tmux_target_full(overrides)
  local base = {
    source = "tmux",
    location = {
      type = "tmux", pane_id = "%3", socket = "/tmp/tmux-501/default",
      server_pid = 4242, server_start = "Mon Dec 19 10:00:00 2026",
      session_id = "$1", window_id = "@2",
    },
    pane_id = "%3",
    session_id = "sess-tmux",
    version = 1,
    agent = "claude",
    generation = 5,
  }
  return vim.tbl_extend("force", base, overrides or {})
end
local missing_loc = tmux_target_full()
missing_loc.location = nil
local ml_res = await_request({
  target = missing_loc, action = "fill", text = "x", transport = make_transport(), timeout_ms = 100,
})
support.eq(ml_res.ok, false, "tmux target without location rejected")
support.eq(ml_res.code, "invalid_target", "location missing code")
local bad_ssh = tmux_target_full({ source = "ssh", host = "-oProxyCommand=x" })
local bs_res = await_request({
  target = bad_ssh, action = "fill", text = "x", transport = make_transport(), timeout_ms = 100,
})
support.eq(bs_res.ok, false, "unsafe ssh host rejected")
support.eq(bs_res.code, "invalid_host", "unsafe ssh host code")

local tr_tm = make_transport()
local tm_done, tm_res = false, nil
local htm = dispatch.request({
  target = tmux_target_full(), action = "fill", text = "tmux text",
  transport = tr_tm, timeout_ms = 500,
}, function(r) tm_done, tm_res = true, r end)
support.wait(function() return tr_tm.count == 1 end, 500)
support.eq(tr_tm.requests[1].target.source, "tmux", "tmux source forwarded")
support.eq(tr_tm.requests[1].target.location.pane_id, "%3", "tmux location forwarded")
support.eq(tr_tm.requests[1].target.location.server_start, "Mon Dec 19 10:00:00 2026", "server start forwarded")
-- Wrong pane/host receipts are ignored; matching one completes.
tr_tm.pending[htm.request_id].respond({
  request_id = htm.request_id, target_version = 1, action = "fill", ok = true,
  pane_id = "%4",
})
tr_tm.pending[htm.request_id].respond({
  request_id = htm.request_id, target_version = 1, action = "fill", ok = true,
  location = { type = "tmux", pane_id = "%4" },
})
vim.wait(60)
support.eq(tm_done, false, "wrong pane receipt ignored")
tr_tm.respond(htm.request_id, { ok = true, status = "filled" })
support.wait(function() return tm_done end, 1000)
support.eq(tm_res.status, "filled", "matching tmux receipt completes")

-- Same pane number on two hosts must not cross-lock or cross-complete.
local tr_x = make_transport()
local tx_done, tx_res = false, nil
local hist = { submit = function()
  local handle = dispatch.request({
    target = tmux_target_full({ source = "ssh", host = "HostA", session_id = "sess-a" }),
    action = "submit", text = "a", transport = tr_x, timeout_ms = 40,
  }, function(r) tx_done, tx_res = true, r end)
  return handle
end }
local host_a = tmux_target_full({ source = "ssh", host = "HostA", session_id = "sess-a" })
local host_b = tmux_target_full({ source = "ssh", host = "HostB", session_id = "sess-b" })
local ha_done, ha_res = false, nil
local hb_done, hb_res = false, nil
local hold_transport = make_transport()
hold_transport.request = function(req, respond)
  hold_transport.count = hold_transport.count + 1
  hold_transport.pending[req.request_id] = { req = req, respond = respond }
end
local hha = dispatch.request({
  target = host_a, action = "submit", text = "a", transport = hold_transport, timeout_ms = 40,
}, function(r) ha_done, ha_res = true, r end)
support.wait(function() return ha_done end, 1000)
support.eq(ha_res.status, "unknown", "host A timeout unknown")
support.eq(dispatch.has_unknown_lock(host_a), true, "host A locked")
support.eq(dispatch.has_unknown_lock(host_b), false, "same pane id on host B not locked")
support.eq(dispatch.has_unknown_lock(tmux_target_full()), false, "local pane %3 not locked by ssh host A")
local lock_a = await_request({
  target = host_a, action = "submit", text = "a again", transport = hold_transport, timeout_ms = 50,
})
support.eq(lock_a.code, "unknown_requires_review", "host A replay blocked")
local hb_done2, hb_res2 = false, nil
local hhb = dispatch.request({
  target = host_b, action = "fill", text = "b", transport = hold_transport, timeout_ms = 500,
}, function(r) hb_done2, hb_res2 = true, r end)
support.wait(function() return hold_transport.count == 2 end, 500)
-- A receipt for host A cannot complete host B request even with same request id shape.
hold_transport.pending[hhb.request_id].respond({
  request_id = hhb.request_id, target_version = 1, action = "fill", ok = true, host = "HostA",
})
vim.wait(60)
support.eq(hb_done2, false, "cross-host receipt ignored")
hold_transport.respond(hhb.request_id, { ok = true, status = "filled", host = "HostB" })
support.wait(function() return hb_done2 end, 1000)
support.eq(hb_res2.status, "filled", "host B request completes with its own receipt")
-- New registration generation is a distinct target identity.
local gen6 = tmux_target_full({ generation = 6 })
support.truthy(dispatch.target_key(gen6) ~= dispatch.target_key(tmux_target_full()),
  "generation changes target identity key")
target_mod.reset()
dispatch.reset()
print("PASS dispatch unit suite (tmux identity)")

-- ssh_tty dispatch unit checks: location_id key isolation, generation required,
-- snapshot auth mismatch blocked before transport.
do
  support.configure({
    output = {
      cmux = { enabled = false, dispatch_timeout_ms = 300 },
      tmux = {
        enabled = true, local_enabled = false, dispatch_timeout_ms = 300,
        hosts = { { ssh = "HostA", alias = "HostA" } },
      },
    },
  })
  target_mod.reset()
  dispatch.reset()
  local base_tty = {
    source = "ssh", host = "HostA", session_id = "ssh-tty-s1", agent = "claude",
    generation = 4, version = 1,
    location = { type = "ssh_tty", tty = "/dev/pts/2", location_id = "kk1" },
    actions = { fill = true, submit = true },
  }
  local same_tty_other_inst = vim.deepcopy(base_tty)
  same_tty_other_inst.location.location_id = "kk2"
  support.truthy(dispatch.target_key(base_tty) ~= dispatch.target_key(same_tty_other_inst),
    "dispatch unknown-lock key differs by location_id even on same TTY")
  local missing_gen = vim.deepcopy(base_tty)
  missing_gen.generation = nil
  local mg_res = await_request({ target = missing_gen, action = "fill", text = "x", transport = hold_transport, timeout_ms = 50 })
  support.eq(mg_res.ok, false, "ssh_tty missing generation rejected pre-send")
  support.eq(mg_res.definite, true, "ssh_tty missing generation failure definite")

  local bound_tty = target_mod.bind(0, base_tty)
  assert(bound_tty)
  local tsnap = assert(target_mod.snapshot(0))
  local forged = vim.deepcopy(tsnap)
  forged.location = { type = "ssh_tty", tty = "/dev/pts/2", location_id = "kk-replaced" }
  local hold_before_forged = hold_transport.count or 0
  local f_res = await_request({ target = forged, action = "fill", text = "x", tabpage = 0, transport = hold_transport, timeout_ms = 50 })
  support.eq(f_res.code, "authorization_revoked", "forged location on valid auth_id rejected before transport")
  support.eq(hold_transport.count or 0, hold_before_forged, "forged auth never touched transport")
  target_mod.reset()
  dispatch.reset()
  support.configure({
    output = {
      cmux = { enabled = false, dispatch_timeout_ms = 300 },
      tmux = { enabled = false, local_enabled = true, hosts = {}, dispatch_timeout_ms = 300 },
    },
  })
  print("PASS dispatch unit suite (ssh_tty keys and auth)")
end
