-- Offline SSH transport/provider integration tests using a protocol/fault
-- simulator (tests/fixtures/fake_ssh.py). Real OpenSSH and cross-host
-- acceptance are covered separately by the live acceptance run.
local support = dofile("tests/support.lua")
local fs = require("s2t.util.fs")
local uv = vim.uv or vim.loop

local fake_bin = support.root .. "/fake-ssh"
local fake_src = "tests/fixtures/fake_ssh.py"
support.write_file(fake_bin, assert(support.read_file(fake_src)))
vim.fn.system({ "chmod", "700", fake_bin })

local state_dir = support.root .. "/fake-ssh-state"
vim.fn.mkdir(state_dir .. "/pids", "p")
local map_path = support.root .. "/fake-ssh-map.json"
support.write_file(map_path, vim.json.encode({ HostA = "A", HostB = "B", Slow = "S" }))
local log_path = support.root .. "/fake-ssh.log"
local faults_path = state_dir .. "/faults.json"
vim.env.S2T_SSH_BIN = fake_bin
vim.env.FAKE_SSH_DIR = state_dir
vim.env.FAKE_SSH_MAP = map_path
vim.env.FAKE_SSH_LOG = log_path

local ssh = require("s2t.output.ssh")
local dispatch = require("s2t.output.dispatch")
local target_mod = require("s2t.core.target")
local receiver_manager = require("s2t.output.receiver_manager")

local function configure(hosts, local_enabled)
  support.configure({
    output = {
      cmux = { enabled = false, dispatch_timeout_ms = 300 },
      tmux = {
        enabled = true,
        local_enabled = local_enabled == true,
        hosts = hosts,
        dispatch_timeout_ms = 800,
      },
    },
  })
end

local function write_faults(map)
  if next(map) == nil then
    support.write_file(faults_path, "{}")
    return
  end
  support.write_file(faults_path, vim.json.encode(map))
end

local function reset_hosts()
  for _, id in ipairs({ "A", "B", "S" }) do
    support.write_file(state_dir .. "/" .. id .. ".json", vim.json.encode({ messages = {} }))
  end
end

local function host_messages(id)
  local raw = support.read_file(state_dir .. "/" .. id .. ".json")
  if not raw then
    return {}
  end
  local ok, obj = pcall(vim.json.decode, raw)
  if not ok or type(obj) ~= "table" then
    return {}
  end
  return obj.messages or {}
end

local function read_ssh_log()
  local raw = support.read_file(log_path)
  local out = {}
  if not raw then
    return out
  end
  for line in raw:gmatch("[^\n]+") do
    local ok, obj = pcall(vim.json.decode, line)
    if ok and type(obj) == "table" then
      out[#out + 1] = obj
    end
  end
  return out
end

local function await(call, timeout, label)
  local done, result = false, nil
  call(function(res)
    result = res
    done = true
  end)
  local ok = vim.wait(timeout or 4000, function() return done end, 10)
  assert(ok, "timed out awaiting " .. (label or "callback"))
  return result
end

local function make_target(host, overrides)
  local id = ({ HostA = "A", HostB = "B", Slow = "S" })[host] or "A"
  local code = string.byte(id)
  local base = {
    source = "ssh", host = host, host_label = host,
    location = {
      type = "tmux", pane_id = "%3", tmux_session_id = "$1", window_id = "@2",
      pane_tty = "/dev/ttys" .. tostring(code),
      socket = "/tmp/fake-tmux-" .. id, server_pid = 1000 + code,
      server_start = "start-" .. id,
    },
    pane_id = "%3",
    session_id = "sess-" .. id,
    agent = "claude",
    generation = 5,
    terminal = { kind = "tmux", session = "remote-" .. id, window = "claude",
      window_index = 0, pane = "%3", pane_index = 0 },
    label = host .. " · remote-" .. id .. " · claude · %3",
    actions = { fill = true, submit = true },
    version = 1,
  }
  return vim.tbl_extend("force", base, overrides or {})
end

local function bind_snapshot(tab, target)
  local bound = target_mod.bind(tab, target)
  assert(bound, "bind failed")
  return assert(target_mod.snapshot(tab))
end

local function run_request(snap, tab, action, text, opts)
  opts = opts or {}
  local done, res, count = false, nil, 0
  dispatch.request({
    target = snap,
    action = action,
    text = text,
    tabpage = tab,
    timeout_ms = opts.timeout_ms or 1200,
    acknowledge_unknown = opts.acknowledge_unknown,
  }, function(r)
    count = count + 1
    res = r
    done = true
  end)
  local ok = vim.wait(opts.wait_ms or 5000, function() return done end, 10)
  assert(ok, "timed out awaiting dispatch result")
  return res, function() return count end
end

target_mod.reset()
dispatch.reset()
ssh.reset()
for _, f in ipairs({ log_path }) do
  vim.fn.delete(f)
end
vim.env.FAKE_SSH_LOG = log_path
write_faults({})
reset_hosts()
configure({
  { ssh = "HostA", alias = "HostA", dispatch_timeout_ms = 800 },
  { ssh = "HostB", alias = "HostB", dispatch_timeout_ms = 800 },
}, false)

-- 1. Remote-only listing: two hosts with the same pane id route by host, args safe.
local listed = await(function(cb)
  target_mod.list_candidates({ force = true }, cb)
end, 4000, "remote-only list")
assert(listed.ok, "remote-only list ok: " .. vim.inspect(listed))
support.eq(#listed.candidates, 2, "two remote candidates listed")
local by_host = {}
for _, cand in ipairs(listed.candidates) do
  by_host[cand.host] = cand
  support.eq(cand.source, "ssh", "remote candidate source ssh")
  support.eq(cand.location.pane_id, "%3", "remote candidate keeps same pane id")
end
support.truthy(by_host.HostA and by_host.HostB, "both hosts represented")
support.truthy(by_host.HostA.label:find("HostA", 1, true) ~= nil, "HostA label carries alias")
support.truthy(by_host.HostB.label:find("HostB", 1, true) ~= nil, "HostB label carries alias")
support.eq(by_host.HostA.session_id, "sess-A", "HostA session mapped")
support.eq(by_host.HostB.session_id, "sess-B", "HostB session mapped")
support.truthy(target_mod.target_identity_key(by_host.HostA) ~= target_mod.target_identity_key(by_host.HostB),
  "same pane id on different hosts has distinct target identity")
local logged = read_ssh_log()
support.truthy(#logged >= 2, "ssh invocations logged")
for _, entry in ipairs(logged) do
  local joined = table.concat(entry.argv, " ")
  support.truthy(joined:find("BatchMode=yes", 1, true) ~= nil, "argv forces BatchMode")
  support.truthy(joined:find("StrictHostKeyChecking=yes", 1, true) ~= nil,
    "argv forces strict host key checking")
  support.truthy(joined:find("ControlPath=", 1, true) ~= nil, "argv uses isolated control path")
  local ctl = joined:match("ControlPath=([^ ]+)")
  support.truthy(ctl ~= nil and #ctl < 100, "control path stays below OpenSSH socket limit: " .. tostring(ctl))
  support.truthy(joined:find("-T", 1, true) ~= nil, "argv disables PTY")
  support.truthy(joined:find("s2t-remote.py", 1, true) ~= nil, "argv launches fixed helper command")
  support.truthy(joined:find("hello", 1, true) == nil, "prompt text never appears in argv")
  support.truthy(entry.argv[#entry.argv - 1] ~= nil and entry.argv[#entry.argv - 1]:sub(1, 1) ~= "-",
    "host alias is not an option prefix")
end

-- 2. Slow host timeout does not block local candidate availability; child cleaned up.
vim.fn.delete(log_path)
configure({
  { ssh = "HostA", alias = "HostA", dispatch_timeout_ms = 800 },
  { ssh = "Slow", alias = "Slow", dispatch_timeout_ms = 120 },
}, true)
write_faults({ Slow = { delay_ready_ms = 2000 } })
local local_state = {
  source = "tmux", socket = "/tmp/local-tmux", server_pid = 777,
  server_start = "start-local", order = { "%0" },
  panes = {
    ["%0"] = {
      pane_id = "%0", pane_tty = "/dev/ttys9", tmux_session_id = "$0",
      window_id = "@0", session_name = "local", window_name = "claude",
      window_index = 0, pane_index = 0, visible = true, attached = true,
      hidden_reason = nil,
    },
  },
}
local local_loc = {
  type = "tmux", pane_id = "%0", tmux_session_id = "$0", window_id = "@0",
  pane_tty = "/dev/ttys9", socket = "/tmp/local-tmux", server_pid = 777,
  server_start = "start-local",
}
local local_inspect = {
  status = "verified", capabilities = { "signed_auth", "tmux_v1" },
  sessions = {
    { session_id = "sess-local", agent = "claude", generation = 1, location = local_loc,
      actions = { "fill", "submit" }, live = true },
  },
}
local started = uv.hrtime()
local mixed = await(function(cb)
  target_mod.list_candidates({
    force = true, tmux_state = local_state, local_sessions = {},
    receiver_inspect = local_inspect,
  }, cb)
end, 4000, "mixed local + slow host list")
local elapsed_ms = math.floor((uv.hrtime() - started) / 1e6)
support.truthy(elapsed_ms < 1200, "slow host timeout bounded: " .. tostring(elapsed_ms) .. "ms")
local found_local, found_remote = false, false
for _, cand in ipairs(mixed.candidates or {}) do
  if cand.source == "tmux" and cand.pane_id == "%0" then found_local = true end
  if cand.source == "ssh" and cand.host == "HostA" then found_remote = true end
  support.truthy(cand.host ~= "Slow", "slow host produced no candidate during timeout")
end
support.truthy(found_local, "local candidate selectable despite slow host")
support.truthy(found_remote, "fast remote host candidate present")
support.truthy(type(mixed.remote_errors) == "table" and #mixed.remote_errors >= 1,
  "slow host timeout reported per-host")
support.eq(mixed.remote_errors[1].host, "Slow", "remote error names slow host")
support.eq(mixed.remote_errors[1].error, "host_timeout", "slow host timeout error")
support.wait(function()
  local files = vim.fn.glob(state_dir .. "/pids/*.pid", false, true)
  return type(files) == "table" and #files == 0
end, 1500)
write_faults({})
configure({
  { ssh = "HostA", alias = "HostA", dispatch_timeout_ms = 800 },
  { ssh = "HostB", alias = "HostB", dispatch_timeout_ms = 800 },
}, false)

-- 3. Fill/submit to two hosts with the same pane id never cross routes.
vim.fn.delete(log_path)
reset_hosts()
dispatch.reset()
target_mod.reset()
local tab = vim.api.nvim_get_current_tabpage()
local snap_a = bind_snapshot(tab, make_target("HostA"))
local res_fill = run_request(snap_a, tab, "fill", "hello host A")
support.eq(res_fill.ok, true, "HostA fill succeeded")
support.eq(res_fill.status, "filled", "HostA fill status")
local msgs_a = host_messages("A")
support.eq(#msgs_a, 1, "HostA received exactly one message")
support.eq(msgs_a[1].text, "hello host A", "HostA payload exact")
support.eq(#host_messages("B"), 0, "HostB untouched by HostA fill")
target_mod.reset()
dispatch.reset()
local snap_b = bind_snapshot(tab, make_target("HostB"))
local res_submit = run_request(snap_b, tab, "submit", "hello host B")
support.eq(res_submit.ok, true, "HostB submit succeeded")
support.eq(res_submit.status, "submitted", "HostB submit status")
local msgs_b = host_messages("B")
support.eq(#msgs_b, 1, "HostB received exactly one message")
support.eq(msgs_b[1].text, "hello host B", "HostB payload exact")
support.eq(#host_messages("A"), 1, "HostA untouched by HostB submit")
for _, entry in ipairs(read_ssh_log()) do
  local joined = table.concat(entry.argv, " ")
  support.truthy(joined:find("hello", 1, true) == nil, "prompt text never in argv")
end

-- 4. Pre-ready faults: definite failure, zero body writes, no replay lock.
local pre_ready_cases = {
  { faults = { A = { mode = "host_key_changed" } }, code = "host_key_changed" },
  { faults = { A = { mode = "helper_missing" } }, code = "helper_missing" },
  { faults = { A = { mode = "unreachable" } }, code = "ssh_unreachable" },
  { faults = { A = { mode = "garbage" } }, code = "ssh_bad_frame" },
  { faults = { A = { mode = "oversize_stdout" } }, code = "frame_too_large" },
  { faults = { A = { mode = "drop_before_ready" } }, code = "ssh_failed" },
  { faults = { A = { ready_wrong_rid = true } }, code = "rid_mismatch" },
  { faults = { A = { missing_instance = true } }, code = "invalid_host_instance" },
  { faults = { A = { verify_not_ready = "hub_tmux_unsupported" } }, code = "hub_tmux_unsupported" },
  { faults = { A = { deliver_reject = "target_changed" } }, code = "target_changed" },
}
for _, case in ipairs(pre_ready_cases) do
  write_faults(case.faults)
  reset_hosts()
  dispatch.reset()
  target_mod.reset()
  vim.fn.delete(log_path)
  local snap = bind_snapshot(tab, make_target("HostA"))
  local res = run_request(snap, tab, "submit", "must-not-reach-" .. case.code, { timeout_ms = 900 })
  support.eq(res.ok, false, case.code .. ": failure expected")
  support.eq(res.definite, true, case.code .. ": definite pre-ready failure")
  support.eq(res.code, case.code, case.code .. ": error code mapped")
  support.eq(#host_messages("A"), 0, case.code .. ": zero body writes")
  support.eq(dispatch.has_unknown_lock(snap), false, case.code .. ": no unknown replay lock")
end
write_faults({})
reset_hosts()
dispatch.reset()
target_mod.reset()
local snap_recover = bind_snapshot(tab, make_target("HostA"))
local res_recover = run_request(snap_recover, tab, "fill", "recovered", { timeout_ms = 1200 })
support.eq(res_recover.ok, true, "recovery after pre-ready faults succeeds")
support.eq(#host_messages("A"), 1, "recovery delivered exactly once")

-- 5. Pre-ready timeout is a definite failure and cleans up the child process.
vim.fn.delete(log_path)
write_faults({ A = { delay_ready_ms = 1600 } })
reset_hosts()
dispatch.reset()
target_mod.reset()
local snap_timeout = bind_snapshot(tab, make_target("HostA"))
local res_to = run_request(snap_timeout, tab, "submit", "too slow before ready", { timeout_ms = 120 })
support.eq(res_to.ok, false, "pre-ready timeout fails")
support.eq(res_to.definite, true, "pre-ready timeout is definite")
support.eq(res_to.code, "timeout_before_delivery", "pre-ready timeout code")
support.eq(#host_messages("A"), 0, "pre-ready timeout zero body writes")
support.eq(dispatch.has_unknown_lock(snap_timeout), false, "pre-ready timeout leaves no unknown lock")
support.wait(function()
  local files = vim.fn.glob(state_dir .. "/pids/*.pid", false, true)
  return type(files) == "table" and #files == 0
end, 1500)
write_faults({})

-- 6. Outgoing oversized frame is rejected before the body boundary.
reset_hosts()
dispatch.reset()
target_mod.reset()
local snap_big = bind_snapshot(tab, make_target("HostA"))
local big_res = run_request(snap_big, tab, "fill", string.rep("a", 70000), { timeout_ms = 1200 })
support.eq(big_res.ok, false, "oversized frame rejected")
support.eq(big_res.definite, true, "oversized frame definite pre-body failure")
support.eq(big_res.code, "frame_too_large", "oversized frame code")
support.eq(#host_messages("A"), 0, "oversized frame never delivered")
support.eq(dispatch.has_unknown_lock(snap_big), false, "oversized frame not locked")

-- 7. AE3: lost receipt after body -> unknown lock, no auto replay, review then retry.
write_faults({ B = { drop_receipt = true } })
reset_hosts()
dispatch.reset()
target_mod.reset()
local snap_lost = bind_snapshot(tab, make_target("HostB"))
local lost = run_request(snap_lost, tab, "submit", "ae3 submit", { timeout_ms = 1200 })
support.eq(lost.ok, false, "lost receipt not success")
support.eq(lost.status, "unknown", "lost receipt status unknown")
support.eq(lost.definite, false, "lost receipt indefinite")
support.eq(lost.code, "receipt_lost", "lost receipt code")
support.eq(#host_messages("B"), 1, "host recorded exactly one new message")
support.eq(dispatch.has_unknown_lock(snap_lost), true, "unknown lock set after lost receipt")
local blocked = run_request(snap_lost, tab, "submit", "ae3 submit", { timeout_ms = 300 })
support.eq(blocked.ok, false, "blind retry blocked")
support.eq(blocked.code, "unknown_requires_review", "blind retry code")
support.eq(#host_messages("B"), 1, "blind retry did not replay body")
local rev_ok = await(function(cb)
  ssh.revalidate_target(snap_lost, { timeout_ms = 800 }, cb)
end, 3000, "revalidate after lost receipt")
support.eq(rev_ok.ok, true, "reconnect/revalidate reports target live")
support.eq(dispatch.has_unknown_lock(snap_lost), true, "revalidate alone does not clear review lock")
support.eq(#host_messages("B"), 1, "reconnect shows only the single original message")
write_faults({})
local reviewed = run_request(snap_lost, tab, "submit", "ae3 reviewed edit", {
  timeout_ms = 1200, acknowledge_unknown = true,
})
support.eq(reviewed.ok, true, "explicit reviewed retry succeeds")
support.eq(#host_messages("B"), 2, "reviewed edit delivered once")
support.eq(dispatch.has_unknown_lock(snap_lost), false, "lock cleared after reviewed success")

-- 8. Mismatched receipts after body -> unknown, never false success.
for _, mode in ipairs({ "wrong_receipt_version", "wrong_receipt_request_id", "wrong_receipt_rid" }) do
  write_faults({ A = { [mode] = true } })
  reset_hosts()
  dispatch.reset()
  target_mod.reset()
  local snap_m = bind_snapshot(tab, make_target("HostA"))
  local res_m = run_request(snap_m, tab, "fill", "mismatch " .. mode, { timeout_ms = 1200 })
  support.eq(res_m.ok, false, mode .. ": not success")
  support.eq(res_m.status, "unknown", mode .. ": unknown status")
  support.eq(res_m.code, "receipt_mismatch", mode .. ": mismatch code")
  support.eq(#host_messages("A"), 1, mode .. ": body recorded once")
  support.eq(dispatch.has_unknown_lock(snap_m), true, mode .. ": replay lock set")
end
write_faults({})

-- 9. Delivery timeout after body -> unknown once; late result cannot overwrite a new request.
write_faults({ A = { deliver_delay_ms = 450 } })
reset_hosts()
dispatch.reset()
target_mod.reset()
local snap_slow = bind_snapshot(tab, make_target("HostA"))
local slow_done_count = 0
local slow_res = nil
dispatch.request({
  target = snap_slow, action = "submit", text = "slow receipt", tabpage = tab, timeout_ms = 120,
}, function(r)
  slow_done_count = slow_done_count + 1
  slow_res = r
end)
support.wait(function() return slow_done_count >= 1 end, 2000)
support.eq(slow_res.status, "unknown", "timeout after body is unknown")
support.eq(slow_res.definite, false, "timeout after body indefinite")
support.eq(#host_messages("A"), 1, "delayed host recorded body once")
support.wait(function()
  local files = vim.fn.glob(state_dir .. "/pids/*.pid", false, true)
  return type(files) == "table" and #files == 0
end, 1200)
vim.wait(700, function() return false end, 20)
support.eq(slow_done_count, 1, "late response produced no duplicate callback")
write_faults({})
local new_res = run_request(snap_slow, tab, "submit", "new after review", {
  timeout_ms = 1200, acknowledge_unknown = true,
})
support.eq(new_res.ok, true, "new request after review succeeds")
support.eq(new_res.status, "submitted", "new request has its own receipt")
support.eq(#host_messages("A"), 2, "new request delivered once; late old frame did not replay")
vim.wait(200, function() return false end, 10)
support.eq(slow_done_count, 1, "old late success never completed old or new request")

-- 10. Disconnect after body before host delivery is still conservative unknown, then reviewed retry.
write_faults({ A = { drop_deliver = true } })
reset_hosts()
dispatch.reset()
target_mod.reset()
local snap_drop = bind_snapshot(tab, make_target("HostA"))
local drop_res = run_request(snap_drop, tab, "submit", "drop deliver", { timeout_ms = 1200 })
support.eq(drop_res.ok, false, "drop before host delivery not success")
support.eq(drop_res.status, "unknown", "disconnect after body is unknown")
support.eq(drop_res.definite, false, "disconnect after body indefinite")
support.eq(#host_messages("A"), 0, "dropped connection wrote nothing to host")
support.eq(dispatch.has_unknown_lock(snap_drop), true, "unknown lock after disconnect")
write_faults({})
local after_drop = run_request(snap_drop, tab, "submit", "after drop review", {
  timeout_ms = 1200, acknowledge_unknown = true,
})
support.eq(after_drop.ok, true, "reviewed retry after disconnect succeeds")
support.eq(#host_messages("A"), 1, "reviewed retry delivered exactly once")

-- 11. Remote preview, revalidation and refresh go through the SSH provider (no local tmux).
reset_hosts()
dispatch.reset()
target_mod.reset()
local remote_target = make_target("HostA")
local snap_remote = bind_snapshot(tab, remote_target)
local rv = await(function(cb)
  ssh.revalidate_target(snap_remote, { timeout_ms = 800 }, cb)
end, 3000, "remote revalidate")
support.eq(rv.ok, true, "remote revalidate ok")
support.eq(rv.actions.fill, true, "revalidate returns fill action")
support.truthy(rv.target.label:find("HostA", 1, true) ~= nil, "revalidate refreshes host label")
local pv = await(function(cb)
  ssh.preview_target(snap_remote, { flash = true, timeout_ms = 800 }, cb)
end, 3000, "remote preview")
support.eq(pv.status, "ok", "remote preview ok")
support.eq(pv.visible, true, "remote preview visible")
support.eq(pv.flashed, true, "remote preview flash reported")
local refreshed = await(function(cb)
  target_mod.refresh(tab, {}, cb)
end, 3000, "remote refresh")
support.eq(refreshed.status, "ok", "remote refresh resolves via provider")
support.eq(refreshed.visible, true, "remote refresh visible")
local preview_via_target = await(function(cb)
  target_mod.preview(snap_remote, { flash = true, timeout_ms = 800 }, cb)
end, 3000, "target preview ssh")
support.eq(preview_via_target.status, "ok", "target preview delegates to ssh provider")
support.eq(preview_via_target.visible, true, "target preview visible through ssh")

-- 11b. Plain SSH TTY targets (ssh_tty): discovery, binding, delivery isolation,
-- stale generation/location rejection, unknown lock isolation, and U1 remote-only info.
local function write_hub_a(tbl)
  support.write_file(state_dir .. "/A-hub.json", vim.json.encode(tbl))
end
local function ops_log_a()
  local raw = support.read_file(state_dir .. "/A-ops.jsonl")
  if not raw then return {} end
  local out = {}
  for line in raw:gmatch("[^\n]+") do
    local ok, o = pcall(vim.json.decode, line)
    if ok and o and o.op then out[#out + 1] = o.op end
  end
  return out
end
local function ops_count_a(op_name)
  local n = 0
  for _, op in ipairs(ops_log_a()) do
    if op == op_name then n = n + 1 end
  end
  return n
end

configure({ { ssh = "HostA", alias = "Nuc", socket = "/tmp/fake-tmux-A" } }, false)
reset_hosts()
local base_tty_candidates = {
      {
        source = "ssh",
        location = { type = "ssh_tty", tty = "/dev/pts/2", location_id = "locA-pts2-1" },
        tty = "/dev/pts/2", short_id = "pts/2", session_id = "aab4fad9-1111-4", agent = "claude",
        generation = 4, actions = { fill = true, submit = true },
        receiver_status = "connected", delivery_status = "connected",
        label = "remote label", terminal = { kind = "ssh_tty", tty = "/dev/pts/2" },
      },
      {
        source = "ssh",
        location = { type = "ssh_tty", tty = "/dev/pts/3", location_id = "locA-pts3-1" },
        tty = "/dev/pts/3", short_id = "pts/3", session_id = "bb22cc33-2222", agent = "pi",
        generation = 2, actions = { fill = true, submit = true },
        receiver_status = "connected", delivery_status = "connected",
        label = "second tty", terminal = { kind = "ssh_tty", tty = "/dev/pts/3" },
      },
}
local function tty_faults(extra)
  local h = vim.tbl_deep_extend("force", { candidates = vim.deepcopy(base_tty_candidates) }, extra or {})
  write_faults({ HostA = h })
end
tty_faults({})
write_hub_a({
  online = true, capabilities = { "tmux_v1", "multi_agent_v1", "ssh_tty_v1" },
  version = "2.2.0", backend = "go",
  sessions = {
    { location = { type = "ssh_tty", tty = "/dev/pts/2", location_id = "locA-pts2-1" },
      session_id = "aab4fad9-1111-4", agent = "claude", generation = 4,
      actions = { "fill", "submit" }, live = true, foreground = true },
    { location = { type = "ssh_tty", tty = "/dev/pts/3", location_id = "locA-pts3-1" },
      session_id = "bb22cc33-2222", agent = "pi", generation = 2,
      actions = { "fill", "submit" }, live = true, foreground = true },
  },
})

local list_res = await(function(cb)
  ssh.list_candidates({ ssh = "HostA", alias = "Nuc", socket = "/tmp/fake-tmux-A" }, {}, cb)
end, 4000, "ssh_tty list candidates")
support.eq(list_res.ok, true, "ssh_tty list ok")
support.eq(#list_res.candidates, 2, "two ssh_tty candidates returned")
local c_tty1, c_tty2 = list_res.candidates[1], list_res.candidates[2]
support.eq(c_tty1.source, "ssh", "ssh_tty candidate source is ssh")
support.eq(c_tty1.label, "Nuc · SSH · pts/2 · Claude · aab4fad9", "ssh_tty label format matches spec")
support.eq(c_tty1.location.type, "ssh_tty", "candidate location type ssh_tty")
support.eq(c_tty1.pane_id, nil, "ssh_tty candidate has no pane_id")
support.eq(c_tty1.visible, nil, "ssh_tty candidate does not fake visible=false")

local tab_tty1 = vim.api.nvim_get_current_tabpage()
vim.cmd('tabnew')
local tab_tty2 = vim.api.nvim_get_current_tabpage()
vim.api.nvim_set_current_tabpage(tab)
local b1, e1 = target_mod.bind(tab_tty1, c_tty1)
assert(b1, tostring(e1))
local b2, e2 = target_mod.bind(tab_tty2, c_tty2)
assert(b2, tostring(e2))
support.eq(b1.generation, 4, "binding keeps generation")
support.eq(b1.label, "Nuc · SSH · pts/2 · Claude · aab4fad9", "stored binding label normalized")
support.truthy(target_mod.target_identity_key(b1) ~= target_mod.target_identity_key(b2),
  "distinct ssh_tty terminals have distinct identity keys")

-- Two tabs snapshots dispatch fill/submit only to their own target.
local snap1 = assert(target_mod.snapshot(tab_tty1))
local snap2 = assert(target_mod.snapshot(tab_tty2))
local r_fill1 = run_request(snap1, tab_tty1, "fill", "tty1-only-fill")
support.eq(r_fill1.ok, true, "ssh_tty fill succeeds")
support.eq(r_fill1.status, "filled", "ssh_tty fill receipt status")
local msgs_after_1 = host_messages("A")
support.eq(#msgs_after_1, 1, "one delivery after tty1 fill")
support.eq(msgs_after_1[1].session_id, "aab4fad9-1111-4", "fill delivered to tty1 session")
support.eq(msgs_after_1[1].location.location_id, "locA-pts2-1", "deliver payload carries location_id")

local r_sub2 = run_request(snap2, tab_tty2, "submit", "tty2-only-submit")
support.eq(r_sub2.ok, true, "ssh_tty submit succeeds on target2")
support.eq(r_sub2.status, "submitted", "ssh_tty submit receipt status")
local msgs_after_2 = host_messages("A")
support.eq(#msgs_after_2, 2, "two total deliveries after tty2 submit")
support.eq(msgs_after_2[2].session_id, "bb22cc33-2222", "submit delivered to tty2 session")
support.eq(msgs_after_2[2].action, "submit", "second message is submit")

-- Capability-gated action rejected before transport (tty2 only declared fill in Hub session:
-- list candidate had actions from raw override; revalidate enforces fresh actions).
tty_faults({ verify_actions = { fill = true, submit = false } })
local rv_tty2_ok = await(function(cb)
  target_mod.revalidate(snap2, { timeout_ms = 800 }, cb)
end, 3000, "revalidate tty2 direct")
support.eq(rv_tty2_ok.ok, true, "revalidate ssh_tty ok")
support.eq(rv_tty2_ok.actions.submit, false, "revalidate reflects Hub single-action declaration")
local rejected_before = #host_messages("A")
snap2.actions = rv_tty2_ok.actions
local r_blocked_sub = run_request(snap2, tab_tty2, "submit", "must-not-send")
support.eq(r_blocked_sub.ok, false, "undeclared submit rejected")
support.eq(r_blocked_sub.code, "unsupported_action", "unsupported_action code on single-action target")
support.eq(#host_messages("A"), rejected_before, "single-action rejection wrote zero messages")
tty_faults({})

-- Preview/revalidate on ssh_tty: metadata-only, no pane, no fake background flag.
local pv_tty = await(function(cb)
  ssh.preview_target(snap1, { flash = true, timeout_ms = 800 }, cb)
end, 3000, "ssh_tty preview_target")
support.eq(pv_tty.status, "ok", "ssh_tty preview ok")
support.eq(pv_tty.metadata_only, true, "ssh_tty preview metadata_only")
support.eq(pv_tty.visible, nil, "ssh_tty preview does not report visible=false")
support.eq(pv_tty.background, false, "ssh_tty preview not background")
support.eq(pv_tty.flashed, false, "ssh_tty preview never tmux-flashes")

-- Picker renders Nuc · SSH · pts/2 · Claude · aab4fad9 and preview avoids tmux/fake visibility.
local fzf_lines_captured = nil
local prev_fzf = package.loaded["fzf-lua"]
package.loaded["fzf-lua"] = {
  fzf_exec = function(lines, opts) fzf_lines_captured = { lines = lines, opts = opts } end,
}
local saved_cols = vim.o.columns
vim.o.columns = 140
require("s2t.ui.fzf.targets").show()
support.wait(function() return fzf_lines_captured ~= nil end, 3000)
vim.o.columns = saved_cols
package.loaded["fzf-lua"] = prev_fzf
support.truthy(fzf_lines_captured ~= nil, "picker opened for ssh_tty")
local found_spec_label = false
for _, line in ipairs(fzf_lines_captured.lines) do
  if line:find("Nuc · SSH · pts/2 · Claude · aab4fad9", 1, true) then
    found_spec_label = true
    local pv_text = fzf_lines_captured.opts.preview({ line })
    support.truthy(pv_text:find("普通 SSH 终端", 1, true) ~= nil, "picker preview shows terminal type")
    support.truthy(pv_text:find("预览方式: 元数据", 1, true) ~= nil, "picker preview states metadata preview")
    support.truthy(pv_text:find("tmux 窗格", 1, true) == nil, "picker preview omits tmux pane label")
    support.truthy(pv_text:find("可见性: 后台", 1, true) == nil, "picker preview omits fake background")
  end
end
support.truthy(found_spec_label, "picker row matches exact spec label")

-- Remote replacement / tty reuse with new location_id and generation: old binding refused, no delivery.
write_hub_a({
  online = true, capabilities = { "tmux_v1", "multi_agent_v1", "ssh_tty_v1" },
  sessions = {
    { location = { type = "ssh_tty", tty = "/dev/pts/2", location_id = "locA-pts2-NEW" },
      session_id = "new-session-99", agent = "claude", generation = 9,
      actions = { "fill", "submit" }, live = true, foreground = true },
  },
})
local before_stale = #host_messages("A")
local r_old_gen = run_request(snap1, tab_tty1, "fill", "must-not-go-to-new-tty")
support.eq(r_old_gen.ok, false, "old binding after terminal reuse rejected")
support.eq(r_old_gen.status, "failed", "stale identity failure is definite failed (not unknown)")
support.eq(r_old_gen.definite, true, "stale identity failure definite=true")
support.eq(#host_messages("A"), before_stale, "reused TTY received zero writes from old binding")

-- Re-select restores delivery for tty1, and unknown lock on tty1 does not affect tty2.
write_hub_a({
  online = true, capabilities = { "tmux_v1", "multi_agent_v1", "ssh_tty_v1" },
  sessions = {
    { location = { type = "ssh_tty", tty = "/dev/pts/2", location_id = "locA-pts2-NEW" },
      session_id = "new-session-99", agent = "claude", generation = 9,
      actions = { "fill", "submit" }, live = true, foreground = true },
    { location = { type = "ssh_tty", tty = "/dev/pts/3", location_id = "locA-pts3-1" },
      session_id = "bb22cc33-2222", agent = "pi", generation = 2,
      actions = { "fill" }, live = true, foreground = true },
  },
})
local cand_after = await(function(cb)
  ssh.list_candidates({ ssh = "HostA", alias = "Nuc", socket = "/tmp/fake-tmux-A" }, {}, cb)
end, 4000, "list after reconnect")
local found_new
for _, c in ipairs(cand_after.candidates) do
  if c.session_id == "new-session-99" then found_new = c end
end
support.truthy(found_new ~= nil, "new instance discoverable after replacement")
target_mod.bind(tab_tty1, found_new)
local snap1_re = assert(target_mod.snapshot(tab_tty1))
local before_unknown = #host_messages("A")
tty_faults({ drop_receipt = true })
local r_unk = run_request(snap1_re, tab_tty1, "fill", "unknown-once")
support.eq(r_unk.status, "unknown", "lost receipt produces unknown result")
support.eq(dispatch.has_unknown_lock(snap1_re), true, "unknown lock recorded on tty1 identity")
local r_unk_block = run_request(snap1_re, tab_tty1, "fill", "retry-blocked")
support.eq(r_unk_block.code, "unknown_requires_review", "unknown target locked without retry")
tty_faults({})
local r_other_tab = run_request(assert(target_mod.snapshot(tab_tty2)), tab_tty2, "fill", "other-tab-ok")
support.eq(r_other_tab.ok, true, "other ssh_tty target unaffected by unknown lock: " .. tostring(r_other_tab.code) .. " " .. tostring(r_other_tab.message))
support.eq(#host_messages("A"), before_unknown + 2, "exact writes counted (unknown body + other target)")

-- U1: M.info uses remote status only, never local receiver_manager.inspect, omits local Hub port.
target_mod.bind(tab_tty1, found_new)
write_hub_a({
  online = true, capabilities = { "tmux_v1", "multi_agent_v1", "ssh_tty_v1" },
  sessions = {
    { location = { type = "ssh_tty", tty = "/dev/pts/2", location_id = "locA-pts2-NEW" },
      session_id = "new-session-99", agent = "claude", generation = 9,
      actions = { "fill", "submit" }, live = true, foreground = true },
  },
})
local local_inspect_calls = 0
local orig_inspect = receiver_manager.inspect
receiver_manager.inspect = function(_, cb)
  local_inspect_calls = local_inspect_calls + 1
  cb({
    status = "verified", health = { backend = "go", port = 59999, version = "9.9.9" },
    sessions = {}, next_step = "LOCAL_ONLY_HINT",
  })
end
local echo_texts = {}
local orig_echo = vim.api.nvim_echo
vim.api.nvim_echo = function(chunks)
  for _, ch in ipairs(chunks or {}) do echo_texts[#echo_texts + 1] = tostring(ch[1] or "") end
end
local function last_echo_joined()
  local t = {}
  for _, s in ipairs(echo_texts) do t[#t + 1] = s end
  return table.concat(t, "\n")
end
local function call_info_and_wait()
  echo_texts = {}
  require("s2t.ui.fzf.targets").info(tab_tty1, { timeout_ms = 800 })
  local ok = vim.wait(3000, function() return #echo_texts > 0 end, 10)
  support.truthy(ok, "S2TTargetInfo SSH produced output")
  return last_echo_joined()
end

local txt_connected = call_info_and_wait()
support.eq(local_inspect_calls, 0, "SSH info never calls local receiver_manager.inspect")
support.truthy(txt_connected:find("已连接", 1, true) ~= nil, "remote connected shown as connected")
support.truthy(txt_connected:find("远端 Hub: backend=go version=2.2.0", 1, true) ~= nil,
  "remote Hub metadata shown")
support.truthy(txt_connected:find("59999", 1, true) == nil and txt_connected:find("port=", 1, true) == nil,
  "local Hub port never printed")
support.truthy(txt_connected:find("注册代次: 9", 1, true) ~= nil, "info uses fresh response generation")
support.truthy(txt_connected:find("预览方式: 元数据", 1, true) ~= nil, "info notes metadata-only preview")

-- Local unregistered vs remote connected tested above; now local connected vs remote unregistered.
receiver_manager.inspect = function(_, cb)
  local_inspect_calls = local_inspect_calls + 1
  cb({
    status = "verified", health = { backend = "go", port = 59999 },
    sessions = {
      { location = { type = "ssh_tty", tty = "/dev/pts/2", location_id = "locA-pts2-NEW" },
        session_id = "new-session-99", live = true },
    },
  })
end
write_hub_a({ online = true, capabilities = { "ssh_tty_v1" }, sessions = {} })
local txt_unreg = call_info_and_wait()
support.eq(local_inspect_calls, 0, "SSH info still avoids local inspect when local has session")
support.truthy(txt_unreg:find("未注册", 1, true) ~= nil, "remote unregistered shown as unregistered")
support.truthy(txt_unreg:find("已连接", 1, true) == nil, "unregistered not masked as connected")
support.truthy(txt_unreg:find("59999", 1, true) == nil, "local port still omitted")

-- Remote Hub offline: shows offline, omits Hub metadata line, and does not start anything (only status op).
write_hub_a({ online = false, sessions = {} })
local ops_status_before = ops_count_a("status")
local list_before_offline = ops_count_a("list")
local verify_before_offline = ops_count_a("verify")
local txt_offline = call_info_and_wait()
support.truthy(txt_offline:find("离线", 1, true) ~= nil, "offline status shown explicitly")
support.truthy(txt_offline:find("Hub: backend=", 1, true) == nil and txt_offline:find("远端 Hub:", 1, true) == nil,
  "no Hub metadata line when remote Hub offline")
support.truthy(ops_count_a("status") > ops_status_before, "info queried remote status op")
support.eq(ops_count_a("list"), list_before_offline, "info did not run list/install")
support.eq(ops_count_a("verify"), verify_before_offline, "info did not run verify/start")

-- Capability unsupported, backgrounded, identity_stale statuses distinct.
write_faults({ HostA = { status_response = {
  ok = true, hub_online = true, hub = { version = "2.2.0", backend = "go" },
  hub_capabilities = { "tmux_v1" }, status = "capability_blocked",
  reason = "hub_ssh_tty_unsupported", ready = false,
  next_step = "升级远端 Go Hub 以支持普通 SSH 终端",
} } })
local txt_cap = call_info_and_wait()
support.truthy(txt_cap:find("版本或能力不支持", 1, true) ~= nil, "capability_blocked distinguished")
support.truthy(txt_cap:find("升级远端 Go Hub", 1, true) ~= nil, "upgrade next_step shown from response")
tty_faults({})

-- Late response after rebind must not overwrite newer binding info.
local ssh_mod = ssh
local orig_inspect_target = ssh_mod.inspect_target
local queued = {}
ssh_mod.inspect_target = function(t, o, cb)
  queued[#queued + 1] = cb
end
echo_texts = {}
require("s2t.ui.fzf.targets").info(tab_tty1, {})
local candidate_newer = vim.tbl_deep_extend("force", {}, found_new, {
  location = { type = "ssh_tty", tty = "/dev/pts/5", location_id = "locA-pts5-rebind" },
  session_id = "rebound-session", generation = 2,
  label = "Nuc · SSH · pts/5 · Claude · rebound",
})
target_mod.bind(tab_tty1, candidate_newer)
for _, cb in ipairs(queued) do
  cb({ ok = true, status = "ok", ready = true, hub_online = true,
    label = "OLD-LATE-LABEL", generation = 9, actions = { fill = true },
    hub = { version = "2.2.0", backend = "go" } })
end
support.eq(#echo_texts, 0, "late info response after rebind is dropped (zero echo overwrite)")
ssh_mod.inspect_target = orig_inspect_target

receiver_manager.inspect = orig_inspect
vim.api.nvim_echo = orig_echo
write_faults({})
target_mod.reset()
dispatch.reset()
vim.api.nvim_set_current_tabpage(tab)
if vim.api.nvim_tabpage_is_valid(tab_tty2) then
  vim.api.nvim_set_current_tabpage(tab_tty2)
  vim.cmd('tabclose')
  vim.api.nvim_set_current_tabpage(tab)
end

-- 12. Cleanup children and environment.
support.wait(function()
  local files = vim.fn.glob(state_dir .. "/pids/*.pid", false, true)
  return type(files) == "table" and #files == 0
end, 1500)
vim.env.S2T_SSH_BIN = nil
vim.env.FAKE_SSH_DIR = nil
vim.env.FAKE_SSH_MAP = nil
vim.env.FAKE_SSH_LOG = nil
target_mod.reset()
dispatch.reset()
ssh.reset()
support.configure({
  output = {
    cmux = { enabled = false, dispatch_timeout_ms = 300 },
    tmux = { enabled = false, local_enabled = true, hosts = {}, dispatch_timeout_ms = 300 },
  },
})

-- 13. Remote lifecycle commands over the stdio bootstrap entry (package transfer +
-- standalone extracted lifecycle). Uses a fake ssh wrapper that executes the fixed
-- remote command locally against an isolated HOME and a fake Claude CLI.
if vim.fn.executable("go") == 1 then
  local life_root = support.root .. "/lifecycle"
  vim.fn.mkdir(life_root, "p", 448)
  local life_home = life_root .. "/home"
  vim.fn.mkdir(life_home, "p", 448)
  local fake_claude = life_root .. "/fake-claude"
  support.write_file(fake_claude, assert(support.read_file("tests/fixtures/fake_claude_cli.py")))
  vim.fn.system({ "chmod", "700", fake_claude })
  local exec_ssh = life_root .. "/fake-ssh-exec.py"
  support.write_file(exec_ssh, [[#!/usr/bin/env python3
import os, subprocess, sys
alias = sys.argv[-2]
remote = sys.argv[-1]
if alias != "LifeHost":
    sys.stderr.write("ssh: Could not resolve hostname " + alias + "\n")
    raise SystemExit(255)
env = dict(os.environ)
env["HOME"] = os.environ["FAKE_LIFE_HOME"]
for key in ("XDG_DATA_HOME", "CLAUDE_CONFIG_DIR", "S2T_REMOTE_DATA_DIR", "S2T_REMOTE_STATE_FILE",
            "S2T_DATA_DIR"):
    env.pop(key, None)
proc = subprocess.run(remote, shell=True, env=env, capture_output=True, text=True)
open(os.environ["FAKE_LIFE_HOME"] + "/../wrapper.log", "a").write(repr({"argv": sys.argv, "rc": proc.returncode, "out": proc.stdout[:800], "err": proc.stderr[:1200]}) + "\n")
sys.stdout.write(proc.stdout)
sys.stderr.write(proc.stderr)
raise SystemExit(proc.returncode)
]])
  vim.fn.system({ "chmod", "700", exec_ssh })
  vim.env.S2T_SSH_BIN = exec_ssh
  vim.env.FAKE_LIFE_HOME = life_home
  vim.env.S2T_CLAUDE_CLI = fake_claude
  configure({ { ssh = "LifeHost", alias = "LifeHost", dispatch_timeout_ms = 300000 } }, false)
  local data_life = life_home .. "/.local/share/nvim/s2t"
  local doc_before = await(function(cb)
    ssh.remote_doctor("LifeHost", {}, cb)
  end, 15000, "remote doctor before install")
  support.eq(doc_before.ok, true, "remote doctor before install ok")
  support.eq(doc_before.installed.installed, false, "remote doctor reports uninstalled")
  support.truthy(doc_before.system and doc_before.system.platform ~= nil, "remote doctor reports platform")
  support.eq(vim.fn.filereadable(data_life .. "/claude-receiver.json"), 0,
    "remote doctor read-only left no state")
  local installed_remote = await(function(cb)
    ssh.remote_install("LifeHost", { timeout_ms = 180000 }, cb)
  end, 190000, "remote install")
  support.eq(installed_remote.ok, true, "remote install via bootstrap package transfer ok")
  support.eq(installed_remote.installed, true, "remote install reports installed")
  support.truthy(vim.fn.filereadable(data_life .. "/bin/s2t-remote.py") == 1,
    "remote helper installed in private data bin")
  support.truthy(vim.fn.readfile(data_life .. "/bin/s2t-receiver-hub") ~= nil
    and vim.fn.executable(data_life .. "/bin/s2t-receiver-hub") == 1, "remote Go hub installed")
  support.truthy(vim.fn.filereadable(data_life .. "/remote-install/.s2t-install.json") == 1,
    "remote ownership marker written")
  local doc_after = await(function(cb)
    ssh.remote_doctor("LifeHost", {}, cb)
  end, 15000, "remote doctor after install")
  support.eq(doc_after.ok, true, "remote doctor after install ok")
  support.eq(doc_after.installed.installed, true, "remote doctor reports installed")
  support.eq(doc_after.installed.helper_present, true, "remote doctor sees helper")
  support.eq(doc_after.installed.hub_state_present, true, "remote doctor sees state")
  local updated_remote = await(function(cb)
    ssh.remote_update("LifeHost", { timeout_ms = 180000 }, cb)
  end, 190000, "remote update")
  support.eq(updated_remote.ok, true, "remote update via bootstrap ok")
  support.eq(updated_remote.secrets_preserved, true, "remote update preserves agent secrets")
  local uninstalled_remote = await(function(cb)
    ssh.remote_uninstall("LifeHost", {}, cb)
  end, 90000, "remote uninstall")
  support.eq(uninstalled_remote.ok, true, "remote uninstall ok")
  support.eq(uninstalled_remote.uninstalled, true, "remote uninstall reports removed")
  support.eq(vim.fn.filereadable(data_life .. "/bin/s2t-remote.py"), 0, "remote helper removed")
  support.eq(vim.fn.filereadable(data_life .. "/claude-receiver.json"), 1,
    "remote uninstall preserved state/credentials")
  vim.env.S2T_SSH_BIN = nil
  vim.env.FAKE_LIFE_HOME = nil
  vim.env.S2T_CLAUDE_CLI = nil
  vim.fn.delete(life_root, "rf")
  target_mod.reset()
  ssh.reset()
else
  print("SKIP ssh lifecycle integration (go not installed)")
end
print("PASS ssh integration suite")
