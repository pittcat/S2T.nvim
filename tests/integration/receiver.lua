local support = dofile("tests/support.lua")
support.configure({ output = { cmux = { enabled = false, dispatch_timeout_ms = 300 } } })
local dispatch = require("s2t.output.dispatch")
local target_mod = require("s2t.core.target")
dispatch.reset()
target_mod.reset()

local uv = vim.uv or vim.loop

local function hex(text)
  return (text:gsub(".", function(c)
    return string.format("%02x", c:byte())
  end))
end

local function make_transport()
  local self = {
    pending = {},
    probe_waiters = {},
    probe_seq = 0,
    next_fault = nil,
    next_delay_ms = 0,
    cancelled = {},
    replies = {},
    stopped = false,
  }
  self.stdin = uv.new_pipe(false)
  self.stdout = uv.new_pipe(false)
  self.stderr = uv.new_pipe(false)
  local handle, pid = uv.spawn("python3", {
    args = { "-u", "tests/fixtures/receiver.py" },
    cwd = vim.fn.getcwd(),
    stdio = { self.stdin, self.stdout, self.stderr },
  }, function() end)
  assert(handle, "failed to spawn receiver fixture")
  self.handle = handle
  self.pid = pid

  local buf = ""
  local errbuf = ""
  self.stdout:read_start(function(err, chunk)
    if err or not chunk then
      return
    end
    buf = buf .. chunk
    while true do
      local nl = buf:find("\n", 1, true)
      if not nl then
        break
      end
      local line = buf:sub(1, nl - 1)
      buf = buf:sub(nl + 1)
      if line ~= "" then
        local ok, msg = pcall(vim.json.decode, line)
        if ok and type(msg) == "table" then
          vim.schedule(function()
            if self.stopped then
              return
            end
            table.insert(self.replies, msg)
            if msg._probe_id ~= nil and self.probe_waiters[msg._probe_id] then
              local cb = self.probe_waiters[msg._probe_id]
              self.probe_waiters[msg._probe_id] = nil
              cb(msg)
              return
            end
            if msg.request_id ~= nil and self.pending[msg.request_id] then
              local respond = self.pending[msg.request_id]
              local receipt = {
                request_id = msg.request_id,
                target_version = msg.target_version,
                action = msg.action,
                receipt = msg.receipt,
              }
              if msg.receipt == "rejected" or msg.status == "rejected" then
                receipt.ok = false
                receipt.status = "failed"
                receipt.definite = true
                receipt.code = msg.code or "rejected"
                receipt.message = "receiver rejected"
              elseif msg.receipt == "fill" or msg.receipt == "submit" then
                receipt.ok = true
                receipt.status = msg.receipt == "fill" and "filled" or "submitted"
                receipt.definite = true
              else
                receipt.ok = false
                receipt.status = "failed"
                receipt.definite = true
                receipt.code = "invalid_reply"
              end
              respond(receipt)
            end
          end)
        end
      end
    end
  end)
  self.stderr:read_start(function(_, chunk)
    if chunk then
      errbuf = errbuf .. chunk
    end
  end)

  local function write_request(payload)
    assert(not self.stopped, "transport stopped")
    self.stdin:write(vim.json.encode(payload) .. "\n")
  end

  function self.inspect(surface)
    self.probe_seq = self.probe_seq + 1
    local id = self.probe_seq
    local done, result = false, nil
    self.probe_waiters[id] = function(msg)
      result = msg
      done = true
    end
    write_request({ _probe_id = id, surface = surface, action = "inspect" })
    support.wait(function() return done end, 2000)
    result._probe_id = nil
    return result
  end

  function self.change(surface, changes)
    self.probe_seq = self.probe_seq + 1
    local id = self.probe_seq
    local done = false
    self.probe_waiters[id] = function()
      done = true
    end
    local payload = vim.tbl_extend("force", { _probe_id = id, surface = surface, action = "change" }, changes)
    write_request(payload)
    support.wait(function() return done end, 2000)
  end

  function self.request(req, respond)
    self.pending[req.request_id] = respond
    local payload = {
      surface = req.target.surface_id,
      session = req.target.session_id,
      action = req.action,
      text = req.text,
      request_id = req.request_id,
      target_version = req.target_version,
    }
    if self.next_fault then
      payload.fault = self.next_fault
      if self.next_fault == "delay_receipt" then
        payload.delay_ms = self.next_delay_ms
      end
      self.next_fault = nil
      self.next_delay_ms = 0
    end
    write_request(payload)
  end

  function self.cancel(request_id)
    table.insert(self.cancelled, request_id)
  end

  function self.stop()
    if self.stopped then
      return
    end
    self.stopped = true
    pcall(function() self.stdin:close() end)
    pcall(function() self.stdout:close() end)
    pcall(function() self.stderr:close() end)
    if self.handle and not self.handle:is_closing() then
      pcall(self.handle.kill, self.handle, "sigterm")
      pcall(function() self.handle:close() end)
    end
  end

  return self
end

local function target(surface, version)
  return {
    workspace_id = "ws-" .. surface,
    surface_id = surface,
    session_id = surface,
    version = version or 1,
    agent = "sim",
  }
end

local function await_dispatch(opts, transport, timeout_ms)
  local done, result = false, nil
  local handle = dispatch.request(vim.tbl_extend("force", {
    transport = transport,
    timeout_ms = timeout_ms or 1000,
  }, opts), function(res)
    result = res
    done = true
  end)
  support.wait(function() return done end, (timeout_ms or 1000) + 3000)
  return result, handle
end

local function main()
  local transport = make_transport()
  local ok, err = xpcall(function()
    -- 1. Byte fidelity + AE3: fill multiline/Chinese/quotes/backslash then submit refuses to overwrite.
    local text = "中文 \"引号\" \\n 字面反斜杠\n\n第二行 \\\\ 结尾\n```code\nblock\n```\n末行"
    transport.change("b", { session = "b", state = "idle", draft = "" })
    local baseline_b = transport.inspect("b")
    local baseline_a = transport.inspect("a")
    local fill_res = await_dispatch({
      target = target("b", 4),
      action = "fill",
      text = text,
    }, transport)
    support.eq(fill_res.ok, true, "AE3 fill ok")
    support.eq(fill_res.status, "filled", "AE3 fill status")
    local after_fill = transport.inspect("b")
    support.eq(after_fill.draft, text, "draft equals exact text")
    support.eq(#after_fill.events, #baseline_b.events + 1, "fill event recorded once")
    support.eq(after_fill.events[#after_fill.events][1], "fill", "fill event action")
    support.eq(after_fill.events[#after_fill.events][2], hex(text), "fill event exact utf-8 bytes")
    support.eq(#transport.inspect("a").events, #baseline_a.events, "other same-name target untouched")

    local submit_res = await_dispatch({
      target = target("b", 4),
      action = "submit",
      text = "试图覆盖草稿",
    }, transport)
    support.eq(submit_res.ok, false, "AE3 submit after fill rejected")
    support.eq(submit_res.status, "failed", "AE3 rejection failed status")
    support.eq(submit_res.definite, true, "AE3 rejection definite")
    support.eq(submit_res.code, "rejected", "AE3 rejection code")
    local after_submit = transport.inspect("b")
    support.eq(after_submit.draft, text, "AE3 draft not overwritten")
    support.eq(#after_submit.events, #after_fill.events, "AE3 rejected submit wrote no event")

    -- Reset target a for rejection matrix tests.
    local function reset_a()
      transport.change("a", { session = "a", state = "idle", draft = "" })
      local before = transport.inspect("a")
      return before
    end
    for _, state_change in ipairs({
      { label = "exited", changes = { session = "a", state = "exited", draft = "" } },
      { label = "replaced_session", changes = { session = "replacement", state = "idle", draft = "" } },
      { label = "existing_draft", changes = { session = "a", state = "idle", draft = "keep me" } },
      { label = "busy", changes = { session = "a", state = "busy", draft = "" } },
      { label = "approval", changes = { session = "a", state = "approval", draft = "" } },
      { label = "unknown_state", changes = { session = "a", state = "unknown", draft = "" } },
    }) do
      local before = reset_a()
      transport.change("a", state_change.changes)
      for _, action in ipairs({ "fill", "submit" }) do
        local res = await_dispatch({
          target = target("a", 3),
          action = action,
          text = "不会写入",
        }, transport)
        support.eq(res.ok, false, state_change.label .. " " .. action .. " rejected")
        support.eq(res.status, "failed", state_change.label .. " " .. action .. " failed")
        support.eq(res.definite, true, state_change.label .. " " .. action .. " definite")
        support.eq(res.code, "rejected", state_change.label .. " " .. action .. " code")
      end
      local after = transport.inspect("a")
      support.eq(#after.events, #before.events, state_change.label .. " wrote zero events")
      support.eq(after.draft, state_change.changes.draft or after.draft, state_change.label .. " draft untouched")
    end

    -- 2. Lost receipt: receiver writes once, dispatch reports unknown, no auto retry.
    local before_lost = reset_a()
    transport.next_fault = "drop_receipt"
    local lost_res = await_dispatch({
      target = target("a", 5),
      action = "submit",
      text = "lost receipt payload",
    }, transport, 120)
    support.eq(lost_res.status, "unknown", "lost receipt unknown")
    support.eq(lost_res.definite, false, "lost receipt indefinite")
    support.eq(lost_res.code, "timeout", "lost receipt timeout")
    local after_lost = transport.inspect("a")
    support.eq(#after_lost.events, #before_lost.events + 1, "lost receipt receiver wrote exactly once")
    support.eq(after_lost.events[#after_lost.events][2], hex("lost receipt payload"), "lost receipt bytes")
    local retry_blocked = await_dispatch({
      target = target("a", 5),
      action = "submit",
      text = "lost receipt payload",
    }, transport, 300)
    support.eq(retry_blocked.code, "unknown_requires_review", "unknown lock blocks automatic retry")
    support.eq(#transport.inspect("a").events, #after_lost.events, "blocked retry wrote nothing")

    -- 3. Delayed old receipt arrives while new request in flight; only new result completes it.
    local before_stale = reset_a()
    dispatch.clear_unknown(target("a", 6))
    transport.next_fault = "delay_receipt"
    transport.next_delay_ms = 220
    local stale_res = await_dispatch({
      target = target("a", 6),
      action = "submit",
      text = "old delayed",
    }, transport, 80)
    support.eq(stale_res.status, "unknown", "delayed old times out unknown")
    support.eq(stale_res.code, "timeout", "delayed old timed out rather than locked")
    transport.next_fault = "delay_receipt"
    transport.next_delay_ms = 160
    local new_res = await_dispatch({
      target = target("a", 6),
      action = "submit",
      text = "new after edit",
      acknowledge_unknown = true,
    }, transport, 900)
    support.eq(new_res.status, "submitted", "new request completes")
    support.eq(new_res.ok, true, "new request ok")
    local after_stale = transport.inspect("a")
    support.eq(#after_stale.events, #before_stale.events + 2, "two writes recorded for two requests")
    support.eq(after_stale.events[#after_stale.events][2], hex("new after edit"), "second write bytes")
    vim.wait(300)

    -- 4. Explicit rejection allows corrected retry.
    local before_retry = reset_a()
    transport.change("a", { state = "busy", session = "a", draft = "" })
    local rejected = await_dispatch({
      target = target("a", 7), action = "fill", text = "first",
    }, transport)
    support.eq(rejected.definite, true, "busy rejection definite")
    transport.change("a", { state = "idle", session = "a", draft = "" })
    local retried = await_dispatch({
      target = target("a", 7), action = "fill", text = "corrected",
    }, transport)
    support.eq(retried.status, "filled", "retry after explicit rejection succeeds")
    local after_retry = transport.inspect("a")
    support.eq(after_retry.draft, "corrected", "retry draft exact")
    support.eq(#after_retry.events, #before_retry.events + 1, "only successful retry wrote event")

  end, debug.traceback)
  transport.stop()
  if not ok then
    error(err)
  end
end

-- Note: disabled adapter path is covered in tests/unit/dispatch.lua.
main()
print("PASS receiver integration suite")
