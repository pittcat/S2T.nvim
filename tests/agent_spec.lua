local support = dofile("tests/support.lua")
assert(support.ensure_nui(), "nui.nvim is required for agent integration tests")
vim.env.S2T_CONFIG_TEST_ISOLATED = "1"

local uv = vim.uv or vim.loop
local agent = require("s2t.ai.agent")
local provider = require("s2t.ai.provider")
local schema = require("s2t.config.schema")
local orch = require("s2t.core.orchestrator")
local config_mod = require("s2t.config")

local FAKE_PY = [[#!/usr/bin/env python3
import sys, os, json, time, select, fcntl

HERE = os.path.dirname(os.path.abspath(__file__))
EVENTS = os.path.join(HERE, "events.jsonl")

def log_event(obj):
    line = json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n"
    with open(EVENTS, "a", encoding="utf-8") as f:
        fcntl.flock(f.fileno(), fcntl.LOCK_EX)
        f.write(line)
        f.flush()
        fcntl.flock(f.fileno(), fcntl.LOCK_UN)

def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()

class Reader:
    def __init__(self):
        self.buf = bytearray()
    def read_line(self, timeout):
        deadline = time.monotonic() + timeout
        while True:
            idx = self.buf.find(b"\n")
            if idx >= 0:
                raw = bytes(self.buf[:idx])
                del self.buf[:idx+1]
                return raw.rstrip(b"\r")
            rem = deadline - time.monotonic()
            if rem <= 0:
                return None
            r, _, _ = select.select([0], [], [], rem)
            if not r:
                return None
            chunk = os.read(0, 65536)
            if not chunk:
                return b""
            self.buf.extend(chunk)

def cancel_loop(reader, seconds):
    deadline = time.monotonic() + seconds
    while True:
        rem = deadline - time.monotonic()
        if rem <= 0:
            return "timeout"
        raw = reader.read_line(min(rem, 0.2))
        if raw == b"":
            sys.exit(0)
        if raw is None:
            continue
        try:
            m = json.loads(raw.decode("utf-8"))
        except Exception:
            continue
        if isinstance(m, dict) and m.get("type") == "cancel":
            return "cancel"

def emit_result(start, text_out):
    emit({
        "v": 1, "type": "result",
        "request_id": start["request_id"], "revision": start["revision"],
        "target_id": start["target_id"], "text": text_out,
        "model": start.get("model") or "fake-default-model",
        "degrade_codes": [],
        "tool_counts": {"model_requests": 0, "context_requests": 0, "search_requests": 0, "rejected_tool_calls": 0},
        "usage": {"input_tokens": 1, "output_tokens": 2},
    })

def main():
    reader = Reader()
    raw0 = reader.read_line(10.0)
    if not raw0:
        sys.exit(2)
    start = json.loads(raw0.decode("utf-8"))
    text = start.get("text", "")
    rid = start["request_id"]
    rev = start["revision"]
    tid = start["target_id"]
    log_event({
        "event": "start", "pid": os.getpid(), "msg": start,
        "raw_has_applied_empty_obj": '"applied":{}' in json.dumps(start, separators=(",", ":")),
        "env_seen": {
            "DEEPSEEK_API_KEY": os.environ.get("DEEPSEEK_API_KEY"),
            "S2T_DEEPSEEK_API_KEY": os.environ.get("S2T_DEEPSEEK_API_KEY"),
            "DEEPSEEK_MODEL": os.environ.get("DEEPSEEK_MODEL"),
            "S2T_DEEPSEEK_MODEL": os.environ.get("S2T_DEEPSEEK_MODEL"),
            "S2T_AGENT_MODEL": os.environ.get("S2T_AGENT_MODEL"),
            "DOUBAO_API_KEY": os.environ.get("DOUBAO_API_KEY"),
            "S2T_AGENT_BASE_URL": os.environ.get("S2T_AGENT_BASE_URL"),
        },
    })

    if "BIGLINE" in text:
        sys.stdout.write("x" * (300 * 1024) + "\n")
        sys.stdout.flush()
        cancel_loop(reader, 5.0)
        sys.exit(0)

    if "BADJSON" in text:
        sys.stdout.write("{this is not valid json\n")
        sys.stdout.write('{"v":2,"type":"result","request_id":"' + rid + '"}\n')
        sys.stdout.flush()
        emit_result(start, "POLISHED:" + text)
        sys.exit(0)

    if "WRONGENV" in text:
        emit({"v": 1, "type": "result", "request_id": rid, "revision": rev, "target_id": "foreign-target", "text": "BAD-TARGET"})
        emit({"v": 1, "type": "result", "request_id": rid, "revision": rev + 5, "target_id": tid, "text": "BAD-REV"})
        sys.exit(1)

    if "EXITNORESULT" in text:
        sys.exit(3)

    force_hang = os.path.join(HERE, "force_hang_once")
    if os.path.exists(force_hang):
        try:
            os.remove(force_hang)
        except Exception:
            pass
        r = cancel_loop(reader, 60.0)
        if r == "cancel":
            emit({"v": 1, "type": "cancelled", "request_id": rid, "revision": rev})
        sys.exit(0)

    if "HANG" in text:
        r = cancel_loop(reader, 60.0)
        if r == "cancel":
            emit({"v": 1, "type": "cancelled", "request_id": rid, "revision": rev})
        sys.exit(0)

    if "SLOWRES" in text:
        r = cancel_loop(reader, 0.5)
        if r == "cancel":
            emit({"v": 1, "type": "cancelled", "request_id": rid, "revision": rev})
            sys.exit(0)
        emit_result(start, "SLOWOUT:" + text)
        sys.exit(0)

    if "CONCUR" in text:
        r = cancel_loop(reader, 0.3)
        if r == "cancel":
            emit({"v": 1, "type": "cancelled", "request_id": rid, "revision": rev})
            sys.exit(0)
        emit_result(start, "OUT:" + text)
        sys.exit(0)

    if "CTXDICT" in text or "CTXDOC" in text or "CTX" in text:
        if "CTXDICT" in text:
            kind, query = "dictionary", "foo"
        elif "CTXDOC" in text:
            kind, query = "document", "EventLoop"
        else:
            kind, query = "session", "第二种"
        call_id = "call_" + str(os.getpid())
        emit({
            "v": 1, "type": "context_request", "request_id": rid, "call_id": call_id,
            "revision": rev, "target_id": tid, "kind": kind, "query": query,
            "limit": 5, "max_bytes": 2048,
        })
        deadline = time.monotonic() + 1.5
        resp = None
        while time.monotonic() < deadline:
            raw = reader.read_line(max(0.01, deadline - time.monotonic()))
            if raw == b"" or raw is None:
                break
            try:
                m = json.loads(raw.decode("utf-8"))
            except Exception:
                continue
            if isinstance(m, dict) and m.get("type") == "context_response" and m.get("call_id") == call_id:
                resp = m
                break
        if resp is not None:
            log_event({"event": "context_response", "msg": resp})
        if resp is None:
            out = "POLISHED:" + text + "|ctx=noreply"
        elif resp.get("ok"):
            items = resp.get("items") or []
            cand = items[0].get("candidate", "") if items else ""
            export_flag = items[0].get("export_model") if items else None
            out = "POLISHED:" + text + "|ctx=ok|cand=" + cand + "|exp=" + str(export_flag)
        else:
            out = "POLISHED:" + text + "|ctx=" + str(resp.get("reason", "no")) + "|reason"
        emit_result(start, out)
        sys.exit(0)

    if "DIAGOK" in text:
        emit({
            "v": 1, "type": "progress", "request_id": rid, "revision": rev,
            "target_id": tid, "stage": "searching",
        })
        time.sleep(0.02)
        emit({
            "v": 1, "type": "result",
            "request_id": rid, "revision": rev, "target_id": tid,
            "text": "润色后：" + text,
            "model": start.get("model") or "fake-default-model",
            "degrade_codes": [],
            "tool_counts": {"model_requests": 2, "context_requests": 0, "search_requests": 1, "rejected_tool_calls": 0},
            "usage": {"input_tokens": 10, "output_tokens": 5},
            "prompt_version": "P5-R1",
            "diagnostics": {
                "search_authorized": True, "candidates": 2, "verified": 1, "adopted": 1,
                "blocked_reasons": [], "review_status": "passed", "fallback": "none", "elapsed_ms": 42,
            },
        })
        sys.exit(0)

    emit_result(start, "POLISHED:" + text)
    sys.exit(0)

if __name__ == "__main__":
    main()
]]

local function settle(ms)
  vim.wait(ms or 30, function()
    return false
  end)
end

local function keys(seq)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(seq, true, false, true), "x", false)
end

local function focus(handle)
  if handle and handle.winid and vim.api.nvim_win_is_valid(handle.winid) then
    vim.api.nvim_set_current_win(handle.winid)
  end
end

local function close_if_alive(handle)
  if handle and handle.is_alive and handle.is_alive() then
    pcall(handle.close)
  end
end

local function contains_str(haystack, needle)
  return type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil
end

local function has_degrade(result, code)
  if type(result.degrade_codes) ~= "table" then
    return false
  end
  for _, item in ipairs(result.degrade_codes) do
    if item == code then
      return true
    end
  end
  return false
end

local function make_origin()
  vim.cmd("enew!")
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  return buf
end

local tmp_dir = vim.fn.tempname()
vim.fn.mkdir(tmp_dir, "p")
local fake_bin = tmp_dir .. "/fake_agent.py"
local events_file = tmp_dir .. "/events.jsonl"
support.write_file(fake_bin, FAKE_PY)
assert(vim.fn.setfperm(fake_bin, "rwxr-xr-x") == 1)

local function read_events()
  local content = support.read_file(events_file)
  local out = {}
  if not content or content == "" then
    return out
  end
  for line in (content .. "\n"):gmatch("(.-)\n") do
    if line ~= "" then
      local ok, decoded = pcall(vim.json.decode, line)
      if ok and type(decoded) == "table" then
        table.insert(out, { raw = line, obj = decoded })
      end
    end
  end
  return out
end

local function start_events()
  local out = {}
  for _, ev in ipairs(read_events()) do
    if ev.obj.event == "start" then
      table.insert(out, ev)
    end
  end
  return out
end

local function context_response_events()
  local out = {}
  for _, ev in ipairs(read_events()) do
    if ev.obj.event == "context_response" then
      table.insert(out, ev)
    end
  end
  return out
end

local function clear_events_file()
  local fd = io.open(events_file, "w")
  if fd then
    fd:close()
  end
end

local function base_agent_cfg(bin, extra)
  local cfg = {
    enabled = true,
    bin = bin or fake_bin,
    bun_bin = "bun",
    model = nil,
    timeout_ms = 8000,
    max_parallel = 2,
    queue_limit = 4,
    search = false,
    context = {
      model_context = false,
      memory_terms_model = false,
      kinds = {},
    },
  }
  return vim.tbl_deep_extend("force", cfg, extra or {})
end

local function run_agent_once(text, opts, timeout)
  local done, ok_res, err_code, res = false, nil, nil, nil
  local call_opts = vim.tbl_extend("force", opts or {}, {
    on_success = function(r)
      done = true
      ok_res = true
      res = r
    end,
    on_error = function(e)
      done = true
      ok_res = false
      err_code = e
    end,
  })
  local job = agent.process_text(text, call_opts)
  support.wait(function()
    return done == true
  end, timeout or 5000)
  return { ok = ok_res, result = res, err = err_code, job = job }
end

local function test_config_and_provider()
  local defaults = require("s2t.config.defaults").get()
  local default_errors = schema.validate_config(defaults)
  support.eq(#default_errors, 0, "default config has zero schema warnings")
  support.eq(defaults.ai.provider, nil, "ai.provider default nil")
  support.eq(defaults.agent.enabled, false, "agent disabled by default")
  support.eq(defaults.agent.model, nil, "agent model default nil (never deepseek.model)")
  support.eq(defaults.agent.context.model_context, false, "model_context off by default")
  support.eq(defaults.agent.context.memory_terms_model, false, "memory_terms_model off by default")
  support.eq(defaults.agent.search, false, "search off by default")
  support.eq(defaults.deepseek.model, "deepseek-v4-pro", "deepseek model default unchanged")

  local bad = vim.tbl_deep_extend("force", defaults, {
    ai = { provider = "bogus" },
    agent = { enabled = "yes", timeout_ms = -1, model = "", bin = 5, search = 1, context = { kinds = { "bogus_kind" } } },
  })
  local bad_errors = schema.validate_config(bad)
  support.truthy(#bad_errors >= 6, "invalid agent/ai fields produce schema warnings")

  support.configure({ agent = { enabled = false }, ai = { provider = nil }, deepseek = { enabled = true, api_key = nil } })
  config_mod.get().deepseek.api_key = nil
  config_mod.get().ai.provider = nil
  provider.set_default_provider(nil)
  support.eq(provider.is_available("agent"), false, "agent unavailable when disabled")
  local avail = provider.available_providers()
  support.eq(#avail, 0, "no providers listed when deepseek key absent and agent disabled")
  support.eq(provider.get_default_provider(), nil, "no default when unavailable")

  support.configure({ agent = { enabled = true, bin = fake_bin }, ai = { provider = "agent" } })
  config_mod.get().deepseek.api_key = nil
  support.truthy(provider.is_available("agent"), "agent available with executable bin")
  support.eq(provider.get_default_provider(), "agent", "cfg.ai.provider selects agent when configured")
  support.eq(provider.select_provider_interactive(), "agent", "interactive selection honors cfg.ai.provider")
  local av2 = provider.available_providers()
  support.eq(#av2, 1, "agent listed in available_providers")
  support.eq(av2[1].key, "agent", "agent key in available_providers")

  support.configure({ deepseek = { enabled = true, api_key = "sk-test-deepseek" } })
  av2 = provider.available_providers()
  support.eq(#av2, 2, "both deepseek and agent listed")
  support.eq(av2[1].key, "deepseek", "deepseek stays first in available_providers")
  support.eq(provider.get_default_provider(), "agent", "explicit ai.provider still wins")
  support.configure({ ai = { provider = nil } })
  config_mod.get().ai.provider = nil
  provider.set_default_provider(nil)
  support.eq(provider.get_default_provider(), "deepseek", "deepseek stays default when ai.provider nil")
  support.eq(provider.select_provider_interactive(), "deepseek", "deepseek selected by default among multiple")
  provider.set_default_provider("agent")
  support.eq(provider.get_default_provider(), "agent", "session set_default_provider wins")
  support.eq(provider.select_provider_interactive(), "agent", "session default used by interactive selection")
  provider.set_default_provider(nil)

  local deepseek = require("s2t.ai.deepseek")
  local orig_ds = deepseek.process_text
  local ds_called = nil
  deepseek.process_text = function(text, opts)
    ds_called = { text = text, opts = opts }
    return { cancel = function() end }
  end
  local ds_job = provider.process_text("keep me", "deepseek", { task = "vibe coding" })
  deepseek.process_text = orig_ds
  support.truthy(ds_job ~= nil and ds_called and ds_called.text == "keep me", "deepseek provider still routes to deepseek module")

  support.configure({ agent = { enabled = false }, ai = { provider = nil }, deepseek = { api_key = nil } })
  config_mod.get().ai.provider = nil
  config_mod.get().deepseek.api_key = nil
  print("OK agent config/provider section")
end

local function test_agent_direct()
  support.configure({
    agent = base_agent_cfg(fake_bin, { model = nil, timeout_ms = 6000, max_parallel = 2, queue_limit = 4 }),
    deepseek = { enabled = true, api_key = "sk-deepseek-resolved-key", model = "deepseek-v4-pro" },
    doubao = { api_key = "sk-doubao-secret-never-leak" },
  })
  agent._reset_for_test()
  clear_events_file()

  local r1 = run_agent_once("简单润色一下", { agent_window_key = "direct-1", agent_target_id = "anon-target-1" })
  support.truthy(r1.ok, "basic agent success")
  support.eq(r1.result.output_text, "POLISHED:简单润色一下", "basic agent output text")
  support.eq(r1.result.original_text, "简单润色一下", "original_text preserved")
  support.eq(r1.result.model, "fake-default-model", "legacy deepseek.model not injected into agent")

  local ev = start_events()
  support.eq(#ev, 1, "one start frame logged")
  local start_msg = ev[1].obj.msg
  support.eq(start_msg.v, 1, "start v=1")
  support.eq(start_msg.type, "start", "start type")
  support.eq(start_msg.target_id, "anon-target-1", "anonymous target_id passed")
  support.truthy(start_msg.request_id ~= nil and #start_msg.request_id <= 128, "request_id bounded")
  support.truthy(type(start_msg.revision) == "number" and start_msg.revision >= 0, "revision non-negative integer")
  support.truthy(start_msg.capabilities == nil or start_msg.capabilities == vim.NIL, "capabilities omitted when kinds empty")
  support.truthy(start_msg.grants.allowed_context_kinds == nil or start_msg.grants.allowed_context_kinds == vim.NIL,
    "allowed_context_kinds omitted when kinds empty")
  support.truthy(start_msg.memory == nil or start_msg.memory == vim.NIL, "memory omitted by default")
  local env_seen = ev[1].obj.env_seen
  support.eq(env_seen.DEEPSEEK_API_KEY, "sk-deepseek-resolved-key", "only resolved deepseek key passed in env")
  support.truthy(env_seen.S2T_DEEPSEEK_API_KEY == nil or env_seen.S2T_DEEPSEEK_API_KEY == vim.NIL, "S2T_DEEPSEEK_API_KEY not needed")
  support.truthy(env_seen.DEEPSEEK_MODEL == nil or env_seen.DEEPSEEK_MODEL == vim.NIL, "DEEPSEEK_MODEL not passed to agent")
  support.truthy(env_seen.S2T_DEEPSEEK_MODEL == nil or env_seen.S2T_DEEPSEEK_MODEL == vim.NIL, "S2T_DEEPSEEK_MODEL not passed")
  support.truthy(env_seen.S2T_AGENT_MODEL == nil or env_seen.S2T_AGENT_MODEL == vim.NIL, "S2T_AGENT_MODEL unset when model nil")
  support.truthy(env_seen.DOUBAO_API_KEY == nil or env_seen.DOUBAO_API_KEY == vim.NIL, "DOUBAO_API_KEY never passed to agent")

  support.configure({ agent = { model = "deepseek-flash", context = { kinds = { "session", "document" } } } })
  local r_model = run_agent_once("模型选择验证", { agent_window_key = "direct-model" })
  support.truthy(r_model.ok, "model selection run ok")
  support.eq(r_model.result.model, "deepseek-flash", "agent model passed and used by CLI")
  ev = start_events()
  local sm2 = ev[#ev].obj.msg
  support.eq(sm2.model, "deepseek-flash", "start.model explicit model")
  support.eq(sm2.capabilities.context, { "session", "document" }, "capabilities.context JSON array")
  support.eq(sm2.grants.allowed_context_kinds, { "session", "document" }, "allowed_context_kinds JSON array")
  support.eq(ev[#ev].obj.env_seen.S2T_AGENT_MODEL, "deepseek-flash", "S2T_AGENT_MODEL env passed")
  support.truthy(sm2.grants.model_context == false and sm2.grants.search == false, "privacy grants closed by default")

  -- Concurrency: max 2 running, queue limit 4, 2 overflow with immediate busy error.
  support.configure({ agent = base_agent_cfg(fake_bin, { max_parallel = 2, queue_limit = 4 }) })
  agent._reset_for_test()
  local succ, errs = {}, {}
  local max_seen_running = 0
  for i = 1, 8 do
    local idx = i
    agent.process_text("CONCUR item " .. idx, {
      agent_window_key = "pool-win-" .. idx,
      on_success = function(res)
        succ[idx] = res.output_text
      end,
      on_error = function(err)
        errs[idx] = tostring(err)
      end,
    })
  end
  local s_now = agent._pool_stats()
  support.eq(s_now.running, 2, "exactly max_parallel running after burst")
  support.eq(s_now.queued, 4, "queue_limit waiting tasks queued")
  support.truthy(s_now.peak_running <= 2, "peak running <= 2")
  support.wait(function()
    local st = agent._pool_stats()
    if st.running > max_seen_running then
      max_seen_running = st.running
    end
    local done_count = 0
    for _, v in pairs(succ) do done_count = done_count + 1 end
    for _, v in pairs(errs) do if v ~= "agent_busy" then error("unexpected pool error: " .. v) end end
    local busy_count = 0
    for _, e in pairs(errs) do if e == "agent_busy" then busy_count = busy_count + 1 end end
    return done_count == 6 and busy_count == 2
  end, 8000)
  support.truthy(max_seen_running <= 2, "observed running never exceeds 2 while queued tasks drain")
  for i = 1, 6 do
    support.eq(succ[i], "OUT:CONCUR item " .. i, "each parallel/queued task gets its own result " .. i)
  end
  for i = 7, 8 do
    support.eq(errs[i], "agent_busy", "overflow task fails fast with agent_busy " .. i)
    support.eq(succ[i], nil, "overflow task never produces model success")
  end
  support.wait(function()
    local st = agent._pool_stats()
    return st.running == 0 and st.queued == 0 and st.active == 0
  end, 3000)

  -- Queue wait counts into timeout_ms.
  support.configure({ agent = base_agent_cfg(fake_bin, { max_parallel = 1, queue_limit = 4, timeout_ms = 400 }) })
  agent._reset_for_test()
  clear_events_file()
  local q_err1, q_err2, q_succ2 = nil, nil, false
  agent.process_text("HANG running first", {
    agent_window_key = "q-timeout-1",
    on_success = function() end,
    on_error = function(e) q_err1 = tostring(e) end,
  })
  agent.process_text("QUEUED-DOOMED second", {
    agent_window_key = "q-timeout-2",
    on_success = function() q_succ2 = true end,
    on_error = function(e) q_err2 = tostring(e) end,
  })
  support.wait(function()
    return q_err1 == "agent_timeout" and q_err2 == "agent_timeout"
  end, 2000)
  support.eq(q_succ2, false, "queued timeout never succeeds")
  settle(80)
  local starts_after_q = start_events()
  support.eq(#starts_after_q, 1, "queued timeout task never spawned a CLI process")

  -- Parallel distinct windows get their own outputs.
  support.configure({ agent = base_agent_cfg(fake_bin, { max_parallel = 2, queue_limit = 4 }) })
  agent._reset_for_test()
  local pa, pb = nil, nil
  local t0 = uv.now()
  agent.process_text("CONCUR window-A", {
    agent_window_key = "winA", on_success = function(r) pa = r.output_text end, on_error = function() end,
  })
  agent.process_text("CONCUR window-B", {
    agent_window_key = "winB", on_success = function(r) pb = r.output_text end, on_error = function() end,
  })
  support.wait(function()
    return pa ~= nil and pb ~= nil
  end, 2000)
  local elapsed_pair = uv.now() - t0
  support.eq(pa, "OUT:CONCUR window-A", "window A isolated output")
  support.eq(pb, "OUT:CONCUR window-B", "window B isolated output")
  support.truthy(elapsed_pair < 550, "two windows ran concurrently, elapsed=" .. tostring(elapsed_pair))

  -- Same-window supersession: new request silently cancels old.
  clear_events_file()
  local old_succ, old_err, new_res = 0, 0, nil
  agent.process_text("SLOWRES stale first revision", {
    agent_window_key = "win-supersede",
    on_success = function() old_succ = old_succ + 1 end,
    on_error = function() old_err = old_err + 1 end,
  })
  support.wait(function()
    return #start_events() == 1
  end, 2000)
  agent.process_text("fresh second revision", {
    agent_window_key = "win-supersede",
    on_success = function(r) new_res = r.output_text end,
    on_error = function(e) error("unexpected new error: " .. tostring(e)) end,
  })
  support.wait(function()
    return new_res ~= nil
  end, 3000)
  settle(600)
  support.eq(old_succ, 0, "superseded old task never calls on_success")
  support.eq(old_err, 0, "superseded old task silently cancelled without on_error")
  support.eq(new_res, "POLISHED:fresh second revision", "new task result delivered")
  local sup_starts = start_events()
  support.eq(#sup_starts, 2, "both supersession attempts spawned start frames")
  support.truthy(sup_starts[2].obj.msg.revision > sup_starts[1].obj.msg.revision, "revision increases per window")
  local sup_st = agent._pool_stats()
  support.eq(sup_st.running, 0, "pool running drains after supersession")
  support.eq(sup_st.active, 0, "active registry empty after supersession")

  -- Failure modes & protocol validation.
  support.configure({ agent = { bin = tmp_dir .. "/nonexistent-s2t-agent" } })
  local r_nobin = run_agent_once("ORIGINAL-NOBIN", { agent_window_key = "f-nobin" }, 3000)
  support.eq(r_nobin.ok, false, "nonexistent bin fails via on_error")
  support.eq(r_nobin.err, "agent_spawn_failed", "nonexistent bin error code agent_spawn_failed")
  support.configure({ agent = { bin = fake_bin, timeout_ms = 6000 } })

  local r_exit = run_agent_once("EXITNORESULT please", { agent_window_key = "f-exit" }, 3000)
  support.eq(r_exit.ok, false, "exit without terminal frame fails")
  support.eq(r_exit.err, "agent_process_exit", "exit without result code agent_process_exit")

  local r_wrong = run_agent_once("WRONGENV mismatch", { agent_window_key = "f-wrong" }, 3000)
  support.eq(r_wrong.ok, false, "wrong target/revision results never succeed")
  support.eq(r_wrong.err, "agent_process_exit", "wrong envelope results ignored until process exit")

  local r_bad = run_agent_once("BADJSON then good", { agent_window_key = "f-badjson" }, 3000)
  support.truthy(r_bad.ok, "invalid JSON lines ignored safely")
  support.eq(r_bad.result.output_text, "POLISHED:BADJSON then good", "valid result still processed after bad lines")

  local r_big = run_agent_once("BIGLINE overflow", { agent_window_key = "f-bigline" }, 3000)
  support.eq(r_big.ok, false, "oversized frame fails safely")
  support.eq(r_big.err, "frame_too_large", "oversized line code frame_too_large")

  support.configure({ agent = { timeout_ms = 250 } })
  local r_to = run_agent_once("HANG forever", { agent_window_key = "f-timeout" }, 3000)
  support.eq(r_to.ok, false, "running hang times out")
  support.eq(r_to.err, "agent_timeout", "running timeout code agent_timeout")

  support.configure({ agent = { timeout_ms = 6000 } })
  local cancel_done, cancel_err = false, nil
  local t_cancel0 = uv.hrtime()
  local cancel_job = agent.process_text("HANG cancel direct", {
    agent_window_key = "direct-cancel",
    on_success = function() error("cancelled task must not succeed") end,
    on_error = function(e)
      cancel_done = true
      cancel_err = tostring(e)
    end,
  })
  support.wait(function()
    return agent._pool_stats().running == 1
  end, 2000)
  cancel_job.cancel("sigterm")
  support.wait(function()
    return cancel_done == true
  end, 1000)
  local cancel_cb_ms = (uv.hrtime() - t_cancel0) / 1e6
  support.eq(cancel_err, "cancelled", "explicit job.cancel triggers cancelled on_error")
  support.truthy(cancel_cb_ms < 200, "direct job.cancel on_error latency < 200ms")
  support.wait(function()
    local st = agent._pool_stats()
    return st.running == 0 and st.active == 0 and st.open_handles == 0
  end, 2000)

  support.configure({
    agent = { timeout_ms = 6000 },
    deepseek = { api_key = nil },
    doubao = { api_key = nil },
  })
  config_mod.get().deepseek.api_key = nil
  config_mod.get().doubao.api_key = nil
  config_mod.get().agent.model = nil
  print("OK agent direct pool/failure section")
end

local function test_context_and_fixtures()
  local context_mod = require("s2t.memory.context")
  context_mod.clear_session_terms()
  context_mod.add_session_term("prj-agent-ctx", "第二种", "事件回调")
  context_mod.add_session_term("prj-agent-ctx", "刚才第二种", "事件回调")

  support.configure({
    agent = base_agent_cfg(fake_bin, {
      context = { model_context = false, memory_terms_model = false, kinds = { "session", "document" } },
    }),
  })
  agent._reset_for_test()
  clear_events_file()

  local r_ctx = run_agent_once("CTX 刚才第二种怎么办", { agent_window_key = "ctx-1" })
  support.truthy(r_ctx.ok, "context round-trip polish ok")
  support.truthy(contains_str(r_ctx.result.output_text, "|ctx=ok|cand=事件回调|exp=False"),
    "session context item served and used by fake CLI: " .. tostring(r_ctx.result.output_text))

  support.configure({ agent = { context = { model_context = true, kinds = { "session" } } } })
  local r_ctx_grant = run_agent_once("CTX 刚才第二种 export grant", { agent_window_key = "ctx-2" })
  support.truthy(r_ctx_grant.ok and contains_str(r_ctx_grant.result.output_text, "|exp=True"),
    "export_model follows model_context grant")

  support.configure({ agent = { context = { model_context = true, kinds = {} } } })
  local r_ctx_denied = run_agent_once("CTX 刚才第二种 denied", { agent_window_key = "ctx-3" })
  support.truthy(r_ctx_denied.ok and contains_str(r_ctx_denied.result.output_text, "|ctx=denied|reason"),
    "context kind outside allowed kinds denied")

  support.configure({ agent = { context = { model_context = true, kinds = { "dictionary" } } } })
  local r_ctx_dict = run_agent_once("CTXDICT dictionary lookup", { agent_window_key = "ctx-4" })
  support.truthy(r_ctx_dict.ok and contains_str(r_ctx_dict.result.output_text, "|ctx=unavailable|reason"),
    "unserved dictionary kind returns unavailable")

  local doc_buf = vim.api.nvim_create_buf(true, true)
  vim.api.nvim_buf_set_lines(doc_buf, 0, -1, false, { "EventLoop（事件循环） and EventLoop and EventLoop" })
  support.configure({ agent = { context = { model_context = false, kinds = { "document" } } } })
  local r_ctx_doc = run_agent_once("CTXDOC document terms", { agent_window_key = "ctx-5", agent_bufnr = doc_buf })
  support.truthy(r_ctx_doc.ok and contains_str(r_ctx_doc.result.output_text, "cand=EventLoop"),
    "document context terms served from buffer")
  local r_doc_snapshot = run_agent_once("Cmax Tmax", {
    agent_window_key = "ctx-5-snapshot",
    agent_bufnr = doc_buf,
    agent_memory = { mode = "active" },
  })
  support.truthy(r_doc_snapshot.ok, "document snapshot polish ok")
  local doc_start_events = start_events()
  local doc_start = doc_start_events[#doc_start_events].obj.msg
  support.eq(doc_start.memory.document_terms[1].target, "EventLoop", "document terms included in agent memory snapshot")
  support.eq(doc_start.memory.session_terms, nil, "document-only request excludes session terms")
  vim.api.nvim_buf_delete(doc_buf, { force = true })

  local resp_events = context_response_events()
  support.truthy(#resp_events >= 4, "fake CLI logged context_response frames")
  local first_resp = resp_events[1].obj.msg
  support.eq(first_resp.v, 1, "context_response v=1")
  support.eq(first_resp.type, "context_response", "context_response type")
  support.eq(first_resp.ok, true, "session context_response ok=true")
  support.eq(first_resp.items[1].scope, "session", "context item scope session")
  support.eq(first_resp.items[1].export_model, false, "context item export_model false when grant off")
  support.truthy(first_resp.request_id ~= nil and first_resp.call_id ~= nil and type(first_resp.revision) == "number",
    "context_response correlation fields present")
  for _, item in ipairs(first_resp.items) do
    support.truthy(item.rule_id == nil and item.occurrence_id == nil and item.project_id == nil,
      "no internal rule/occurrence/project ids in context item")
  end

  -- Shared cross-project fixtures.
  local fx_dir = "/Users/pittcat/Dev/lua/s2t-agent/tests/fixtures/jsonl"
  local function load_fx(name)
    local raw = support.read_file(fx_dir .. "/" .. name)
    support.truthy(type(raw) == "string", "fixture readable: " .. name)
    local ok, val = pcall(vim.json.decode, raw)
    support.truthy(ok, "fixture valid JSON: " .. name)
    return val, raw
  end

  local start_fx = load_fx("start-confirm-local.json")
  support.eq(start_fx.v, 1, "fixture start v=1")
  support.eq(start_fx.type, "start", "fixture start type")
  local s_text = start_fx.text
  local s_sug = start_fx.memory.suggestions[1]
  support.eq(s_text:sub(s_sug.start + 1, s_sug["end"]), s_sug.source, "fixture suggestion byte offsets match")

  local req_fx = load_fx("context-request-expected.json")
  local valid_fx = load_fx("context-response-valid.json")
  local stale_fx = load_fx("context-response-stale-revision.json")
  local wrong_t_fx = load_fx("context-response-wrong-target.json")
  local denied_fx = load_fx("context-response-denied.json")
  local cancel_fx = load_fx("cancel.json")
  local bad_v_fx = load_fx("invalid-bad-version.json")

  local task_like = {
    request_id = req_fx.request_id,
    revision = req_fx.revision,
    target_id = req_fx.target_id,
    allowed_kinds = { "session", "document" },
    model_context_grant = true,
  }
  context_mod.clear_session_terms()
  context_mod.add_session_term(nil, "刚才第二种", "事件回调")
  local built_resp = agent._build_context_response(task_like, req_fx)
  support.eq(built_resp, valid_fx, "Lua context response matches shared context-response-valid.json fixture")

  support.truthy(agent._matches_task(task_like, valid_fx), "valid context-response envelope matches task")
  support.eq(agent._matches_task(task_like, stale_fx), false, "stale revision fixture rejected by task envelope")
  support.eq(agent._matches_task(task_like, wrong_t_fx), false, "wrong target fixture rejected by task envelope")
  support.eq(denied_fx.ok, false, "denied fixture ok=false")
  support.eq(denied_fx.reason, "denied", "denied fixture reason")
  support.eq(cancel_fx.type, "cancel", "cancel fixture type")
  support.truthy(bad_v_fx.v ~= 1, "invalid-bad-version fixture carries v ~= 1")

  -- Compare Lua-produced start fields against fixture start constraints.
  support.configure({ agent = { context = { model_context = false, kinds = {} } } })
  clear_events_file()
  local snap = {
    mode = "active",
    project_id = "prj-anon-0123456789abcdef",
    document_terms = { { target = "cmux" }, { target = "tmux", alias = "Tmax" } },
    session_terms = { { source = "Cmax", target = "cmux", age_seconds = 5 } },
    suggestions = { { source = "第二种", target = "事件回调", start = 6, ["end"] = 15, origin_kind = "session" } },
  }
  -- Use text where byte range 6..15 holds "第二种" (prefix "刚才" = 6 bytes).
  local text_for_fx = "刚才第二种可以，先别写代码。"
  support.eq(text_for_fx:sub(7, 15), "第二种", "fixture byte offsets align in sample text")
  run_agent_once(text_for_fx, { agent_window_key = "fx-start-win", agent_memory = snap, agent_entry = start_fx.entry, agent_target_id = "sha256-anon-target-7f3a" })
  local fx_ev = start_events()
  support.truthy(#fx_ev == 1, "fixture comparison start captured")
  local built_start = fx_ev[1].obj.msg
  for _, key in ipairs({ "v", "type", "request_id", "revision", "target_id", "entry", "text", "grants" }) do
    support.truthy(built_start[key] ~= nil, "built start has field " .. key)
  end
  support.eq(type(built_start.grants.model_context), type(start_fx.grants.model_context), "model_context boolean type")
  support.eq(type(built_start.grants.memory_terms_model), "boolean", "memory_terms_model boolean")
  support.eq(type(built_start.grants.search), "boolean", "search boolean")
  support.eq(built_start.memory.document_terms[2].alias, "Tmax", "document alias preserved in snapshot")
  support.eq(built_start.memory.session_terms[1].source, "Cmax", "session term preserved in snapshot")
  local raw_line = fx_ev[1].raw
  support.truthy(not contains_str(raw_line, '"applied":{}'), "empty applied never encoded as JSON object {}")
  support.truthy(not contains_str(raw_line, '"suggestions":{}'), "empty suggestions never encoded as JSON object {}")
  support.truthy(not contains_str(raw_line, '"allowed_context_kinds":{}'), "allowed_context_kinds never encoded as {}")

  context_mod.clear_session_terms()
  print("OK agent context/fixtures section")
end

local function find_ctx_upvalue(fn)
  if type(fn) ~= "function" then
    return nil
  end
  for i = 1, 60 do
    local name, val = debug.getupvalue(fn, i)
    if not name then
      break
    end
    if name == "ctx" and type(val) == "table" then
      return val
    end
  end
  return nil
end

local function test_orchestrator_integration()
  local real_client_loaded = package.loaded["s2t.memory.client"]
  local real_dispatch_loaded = package.loaded["s2t.output.dispatch"]
  local target_mod = require("s2t.core.target")
  local doubao = require("s2t.ai.doubao")
  local confirm_mod = require("s2t.ui.nui.confirm")
  local compare_mod = require("s2t.ui.nui.compare")

  local saved = {
    snapshot = target_mod.snapshot,
    revalidate = target_mod.revalidate,
    preview = target_mod.preview,
    list_candidates = target_mod.list_candidates,
    release_auth = target_mod.release_auth,
    transcribe_wav = doubao.transcribe_wav,
    confirm_open = confirm_mod.open,
    compare_open = compare_mod.open,
    select_provider_interactive = provider.select_provider_interactive,
    orig_confirm_buf = vim.api.nvim_get_current_buf(),
  }

  local opened, compares = {}, {}
  local learn_calls = {}
  local next_correct = nil
  local current_snapshot_target = nil

  local fake_client = {}
  function fake_client.init(_cfg, cb)
    if cb then
      cb(true, nil, { v = 1, ok = true, protocol_version = 1, schema_version = 3, db_generation = "g-agent-test" })
    end
    return { cancel = function() end }
  end
  function fake_client.correct(_cfg, payload, cb)
    local spec = next_correct or {}
    vim.schedule(function()
      cb(true, nil, {
        v = 1,
        text = spec.text or payload.text,
        applied = spec.applied or {},
        suggestions = spec.suggestions,
        db_generation = "g-agent-test",
        not_ready = false,
      })
    end)
    return { cancel = function() end }
  end
  function fake_client.learn(_cfg, payload, cb)
    table.insert(learn_calls, vim.deepcopy(payload))
    if cb then
      vim.schedule(function()
        cb(true, nil, { v = 1, candidates = 0, skipped = {}, feedback = { kept = 0 } })
      end)
    end
    return { cancel = function() end }
  end
  function fake_client.analyze(_cfg, _payload, cb)
    if cb then
      vim.schedule(function()
        cb(true, nil, { v = 1, mode = "suggest", enhancement = "available", raw_changes = {}, decisions = {} })
      end)
    end
    return { cancel = function() end }
  end
  function fake_client.format(_cfg, _payload, cb)
    if cb then
      vim.schedule(function() cb(false, { code = "disabled" }) end)
    end
    return { cancel = function() end }
  end
  function fake_client.confirm(_cfg, _payload, cb)
    if cb then vim.schedule(function() cb(true, nil, { v = 1, ok = true }) end) end
    return { cancel = function() end }
  end
  function fake_client.memory(_cfg, _argv, payload, cb)
    if type(payload) == "function" then cb = payload end
    if cb then vim.schedule(function() cb(true, nil, { v = 1, ok = true }) end) end
    return { cancel = function() end }
  end
  function fake_client.command(_cfg, _argv, cb)
    if cb then vim.schedule(function() cb(true, nil, { v = 1, ok = true }) end) end
    return { cancel = function() end }
  end

  package.loaded["s2t.memory.client"] = fake_client

  local remote_target = {
    surface_id = "surface-agent-test",
    workspace_id = "workspace-agent-test",
    label = "S2T Agent · Claude · test",
    visible = true,
    version = 1,
    target_version = 1,
    actions = { fill = true, submit = true },
    agent = "claude",
    session_id = "sess-agent-test",
    session_name = "one",
    window_name = "win",
    pane_id = "%9",
  }
  target_mod.snapshot = function()
    return current_snapshot_target and vim.deepcopy(current_snapshot_target) or nil
  end
  target_mod.revalidate = function(snapshot, _opts, cb)
    vim.schedule(function()
      cb({
        ok = true, status = "ok", reason = "ok", target = vim.deepcopy(snapshot),
        actions = { fill = true, submit = true }, generation = snapshot.generation,
      })
    end)
  end
  target_mod.preview = function(target, _opts, cb)
    vim.schedule(function()
      cb({ status = "ok", visible = true, flashed = true, label = target.label, target = vim.deepcopy(target) })
    end)
  end
  target_mod.list_candidates = function(_, cb)
    vim.schedule(function() cb({ ok = true, candidates = { vim.deepcopy(remote_target) } }) end)
  end
  target_mod.release_auth = function() end

  local fd = {
    requests = {},
    validate_text = function() return true end,
  }
  function fd.request(opts, cb)
    local id = "agent-req-" .. tostring(#fd.requests + 1)
    table.insert(fd.requests, { id = id, opts = vim.deepcopy(opts), cb = cb })
    return { request_id = id, state = "sending" }
  end
  function fd.respond(index, result)
    local item = assert(fd.requests[index], "missing fd request " .. tostring(index))
    item.cb(vim.tbl_extend("force", {
      request_id = item.id,
      target_version = item.opts.target.version or 1,
      action = item.opts.action,
      definite = true,
      elapsed_ms = 1,
    }, result))
  end
  function fd.revoke_tab() end
  function fd.reset() fd.requests = {} end
  package.loaded["s2t.output.dispatch"] = fd

  local last_doubao_opts = nil
  doubao.transcribe_wav = function(_, opts)
    last_doubao_opts = opts
    return { cancel = function() end }
  end
  confirm_mod.open = function(opts)
    local handle = saved.confirm_open(opts)
    table.insert(opened, { handle = handle, opts = opts })
    return handle
  end
  compare_mod.open = function(opts)
    local handle = saved.compare_open(opts)
    table.insert(compares, { handle = handle, opts = opts })
    return handle
  end

  local wav_path = tmp_dir .. "/agent-test.wav"
  support.write_file(wav_path, "RIFF-agent-test-audio")
  local tab0 = vim.api.nvim_get_current_tabpage()
  local observed_cancel_ms = nil
  local pure_rewrite_ok = false

  local function close_all_popups()
    for _, item in ipairs(opened) do close_if_alive(item.handle) end
    for _, item in ipairs(compares) do close_if_alive(item.handle) end
    settle(30)
    opened, compares = {}, {}
    fd.requests = {}
    if vim.api.nvim_tabpage_is_valid(tab0) then
      pcall(vim.api.nvim_set_current_tabpage, tab0)
    end
  end

  local function focus_normal_origin()
    if vim.api.nvim_tabpage_is_valid(tab0) then
      vim.api.nvim_set_current_tabpage(tab0)
    end
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab0)) do
      if vim.api.nvim_win_is_valid(win) then
        local wcfg = vim.api.nvim_win_get_config(win)
        if not wcfg.relative or wcfg.relative == "" then
          vim.api.nvim_set_current_win(win)
          break
        end
      end
    end
  end

  local function find_live_confirm_with_text(txt, min_index)
    for i = #opened, (min_index or 1), -1 do
      local h = opened[i].handle
      if h and h.is_alive() and h.is_alive() and h.get_buf_text() == txt then
        return h, i
      end
    end
    return nil
  end

  local function wait_confirm_text(txt, min_index)
    local found = nil
    support.wait(function()
      local h = find_live_confirm_with_text(txt, min_index)
      found = h
      return h ~= nil
    end, 4000)
    return found
  end

  local function confirm_opts(handle)
    for _, item in ipairs(opened) do
      if item.handle == handle then
        return item.opts
      end
    end
    return nil
  end

  local function start_remote_transcribe(asr_text)
    focus_normal_origin()
    current_snapshot_target = vim.deepcopy(remote_target)
    make_origin()
    local base = #opened
    last_doubao_opts = nil
    orch.transcribe_wav(wav_path)
    support.wait(function() return last_doubao_opts ~= nil end, 2000)
    last_doubao_opts.on_final(asr_text, { duration = 0.5 })
    return base
  end

  local function submit_current_confirm(handle)
    local before_n = #fd.requests
    focus(handle)
    settle(40)
    keys("<CR>")
    support.wait(function() return #fd.requests > before_n end, 3000)
    local idx = #fd.requests
    fd.respond(idx, { ok = true, status = "submitted" })
    return idx
  end

  local ok, err = xpcall(function()
    require("s2t.commands").register()
    require("s2t.init").setup_autocmds()

    -- 1. Real provider routing to agent + snapshot before on_polish + AE7 accept/edit/send learning.
    support.configure({
      memory = { mode = "active", data_dir = tmp_dir .. "/mem", context = { project = false, document = false, session = false } },
      agent = base_agent_cfg(fake_bin),
      ai = { provider = "agent" },
      deepseek = { enabled = true, api_key = "sk-deepseek-present-but-agent-chosen" },
    })
    config_mod.get().deepseek.api_key = "sk-deepseek-present-but-agent-chosen"
    provider.set_default_provider(nil)
    clear_events_file()
    next_correct = {
      text = "Neovim和第二种",
      applied = { { from = "牛维姆", to = "Neovim", source_bytes = { 0, 9 }, display_bytes = { 0, 6 }, rule_id = "r-a1", revision = 1 } },
      suggestions = { { source = "第二种", target = "事件回调", start = 12, ["end"] = 21, origin_kind = "session" } },
    }
    local base1 = start_remote_transcribe("牛维姆和第二种")
    local confirm1 = wait_confirm_text("Neovim和第二种", base1 + 1)
    support.truthy(confirm1 ~= nil, "remote confirm 1 opened with corrected text")
    support.eq(provider.select_provider_interactive(), "agent", "real provider selects configured agent")
    config_mod.get().deepseek.api_key = nil
    focus(confirm1)
    settle(40)
    vim.api.nvim_buf_set_lines(confirm1.bufnr, 0, -1, false, { "Neovim和第二种，继续" })
    local compares_base = #compares
    keys("p")
    support.wait(function() return #compares > compares_base end, 4000)
    local cmp1 = compares[#compares]
    local model_text = "POLISHED:Neovim和第二种，继续"
    support.eq(cmp1.opts.result, model_text, "compare shows fake agent model text")

    local s_events = start_events()
    support.eq(#s_events, 1, "polish spawned one agent CLI")
    local sm = s_events[1].obj.msg
    support.eq(sm.entry, "confirm_remote", "remote confirm start entry label")
    support.truthy(type(sm.target_id) == "string" and #sm.target_id == 16 and not contains_str(sm.target_id, "surface-agent-test"),
      "anonymous target hash sent instead of raw surface id")
    support.truthy(sm.memory ~= nil and type(sm.memory) == "table", "memory snapshot present in start")
    support.eq(sm.memory.mode, "active", "snapshot mode active")
    support.truthy(sm.memory.applied ~= nil and #sm.memory.applied == 1, "snapshot applied captured before on_polish")
    support.eq(sm.memory.applied[1].to, "Neovim", "snapshot applied item to")
    support.eq(sm.memory.applied[1].export_model, false, "snapshot applied export_model=false")
    support.truthy(sm.memory.suggestions ~= nil and #sm.memory.suggestions == 1, "snapshot suggestions captured before ctx.suggestions=nil")
    support.eq(sm.memory.suggestions[1].source, "第二种", "snapshot suggestion source")
    support.eq(sm.memory.suggestions[1].start, 9, "snapshot suggestion mapped start byte offset")
    support.eq(sm.memory.suggestions[1]["end"], 18, "snapshot suggestion mapped end byte offset")
    support.eq(sm.text:sub(sm.memory.suggestions[1].start + 1, sm.memory.suggestions[1]["end"]), "第二种",
      "snapshot suggestion range slices exact source in final text")
    support.eq(sm.memory.suggestions[1].export_model, false, "snapshot suggestion export_model=false")

    focus(cmp1.handle)
    settle(40)
    keys("<CR>")
    local confirm2 = wait_confirm_text(model_text, base1 + 1)
    support.truthy(confirm2 ~= nil, "compare accept reopens confirm with model text")
    support.eq(#fd.requests, 0, "model output not auto-dispatched after compare accept")
    local edited_model = model_text .. "。"
    focus(confirm2)
    settle(40)
    vim.api.nvim_buf_set_lines(confirm2.bufnr, 0, -1, false, { edited_model })
    local learn_base = #learn_calls
    local req_idx = submit_current_confirm(confirm2)
    support.eq(fd.requests[req_idx].opts.text, edited_model, "user-edited model text submitted to target")
    support.eq(fd.requests[req_idx].opts.action, "submit", "remote confirm action submit")
    support.wait(function() return #learn_calls == learn_base + 1 end, 3000)
    local lp1 = learn_calls[#learn_calls]
    support.eq(lp1.segments[1].stage, "asr", "learn segment 1 is asr")
    support.eq(lp1.segments[1].before, "Neovim和第二种", "asr before is displayed baseline")
    support.eq(lp1.segments[1].after, "Neovim和第二种，继续", "asr after contains only human pre-polish edit")
    support.truthy(not contains_str(lp1.segments[1].after, "POLISHED:"), "model rewrite absent from asr after")
    support.eq(lp1.segments[2].stage, "polish_1", "learn segment 2 is polish_1")
    support.eq(lp1.segments[2].before, model_text, "model rewrite recorded as polish_1 before baseline")
    support.eq(lp1.segments[2].after, edited_model, "polish_1 after is only human post-polish edit")
    close_all_popups()

    -- 2. AE7 pure model rewrite accepted with no human edit produces no learn sample of model text.
    next_correct = { text = "简单原文", applied = {}, suggestions = nil }
    local base2 = start_remote_transcribe("简单原文")
    local c2 = wait_confirm_text("简单原文", base2 + 1)
    focus(c2)
    settle(40)
    local learn_base_pure = #learn_calls
    local cb2 = #compares
    keys("p")
    support.wait(function() return #compares > cb2 end, 4000)
    focus(compares[#compares].handle)
    settle(40)
    keys("<CR>")
    local c2_after = wait_confirm_text("POLISHED:简单原文", base2 + 1)
    submit_current_confirm(c2_after)
    settle(200)
    support.eq(#learn_calls, learn_base_pure, "pure model rewrite acceptance yields zero learn payload")
    pure_rewrite_ok = true
    close_all_popups()

    -- 3. Shifted user edit drops unverifiable applied/suggestion byte ranges (never wrong byte ranges).
    next_correct = {
      text = "Neovim和第二种",
      applied = { { from = "牛维姆", to = "Neovim", source_bytes = { 0, 9 }, display_bytes = { 0, 6 } } },
      suggestions = { { source = "第二种", target = "事件回调", start = 12, ["end"] = 21 } },
    }
    clear_events_file()
    local base3 = start_remote_transcribe("牛维姆和第二种")
    local c3 = wait_confirm_text("Neovim和第二种", base3 + 1)
    focus(c3)
    settle(40)
    vim.api.nvim_buf_set_lines(c3.bufnr, 0, -1, false, { "前缀插入：" .. "Neovim和第二种" })
    local cb3 = #compares
    keys("p")
    support.wait(function() return #compares > cb3 end, 4000)
    support.wait(function() return #start_events() == 1 end, 2000)
    local shift_start = start_events()[1]
    local shift_mem = shift_start.obj.msg.memory
    support.truthy(shift_mem == nil or shift_mem == vim.NIL or (shift_mem.applied == nil or shift_mem.applied == vim.NIL),
      "shifted applied range dropped from snapshot")
    if shift_mem ~= nil and shift_mem ~= vim.NIL then
      support.truthy(shift_mem.suggestions == nil or shift_mem.suggestions == vim.NIL, "shifted suggestion range dropped")
    end
    support.truthy(not contains_str(shift_start.raw, '"applied":{}'), "dropped applied omitted instead of {}")
    close_all_popups()

    -- 4. Compare reject (q) returns pre-polish text without learning.
    next_correct = { text = "回退基线原文", applied = {}, suggestions = nil }
    local base4 = start_remote_transcribe("回退基线原文")
    local c4 = wait_confirm_text("回退基线原文", base4 + 1)
    focus(c4)
    settle(40)
    vim.api.nvim_buf_set_lines(c4.bufnr, 0, -1, false, { "回退基线原文-手改" })
    local cb4 = #compares
    keys("p")
    support.wait(function() return #compares > cb4 end, 4000)
    focus(compares[#compares].handle)
    settle(30)
    keys("q")
    local c4_back = wait_confirm_text("回退基线原文-手改", base4 + 1)
    support.truthy(c4_back ~= nil, "compare reject restores pre-polish confirm text")
    close_all_popups()

    -- 5. Scenario ⑤: human edit -> polish (HANG via force file) -> M.cancel -> retry -> send.
    next_correct = { text = "用牛维姆测试取消重试", applied = {}, suggestions = nil }
    local base5 = start_remote_transcribe("用牛维姆测试取消重试")
    local c5 = wait_confirm_text("用牛维姆测试取消重试", base5 + 1)
    focus(c5)
    settle(40)
    local edited5 = "请用牛维姆测试取消重试"
    vim.api.nvim_buf_set_lines(c5.bufnr, 0, -1, false, { edited5 })
    support.write_file(tmp_dir .. "/force_hang_once", "1")
    local cb5 = #compares
    local learn_base5 = #learn_calls
    keys("p")
    support.wait(function() return #start_events() >= 1 end, 3000)
    settle(80)
    support.eq(#compares, cb5, "hanging polish has not opened compare")
    local t_cancel = uv.hrtime()
    orch.cancel()
    local c5_recovered = wait_confirm_text(edited5, base5 + 1)
    local cancel_ms = (uv.hrtime() - t_cancel) / 1e6
    observed_cancel_ms = cancel_ms
    support.truthy(c5_recovered ~= nil, "cancel reopens editable confirm with pre-polish text")
    support.truthy(cancel_ms < 200, "cancel-to-recover elapsed < 200ms, got " .. tostring(cancel_ms))
    support.eq(c5_recovered.get_state(), "pending", "recovered confirm state pending (editable)")
    support.truthy(not vim.api.nvim_get_option_value("readonly", { buf = c5_recovered.bufnr }),
      "recovered confirm buffer not readonly")
    support.wait(function() return agent._pool_stats().running == 0 end, 2000)

    focus(c5_recovered)
    settle(40)
    keys("p")
    support.wait(function() return #compares > cb5 end, 4000)
    focus(compares[#compares].handle)
    settle(40)
    keys("<CR>")
    local model5 = "POLISHED:" .. edited5
    local c5_model = wait_confirm_text(model5, base5 + 1)
    local r_idx5 = submit_current_confirm(c5_model)
    support.eq(fd.requests[r_idx5].opts.text, model5, "retried polished text submitted")
    support.wait(function() return #learn_calls == learn_base5 + 1 end, 3000)
    local lp5 = learn_calls[#learn_calls]
    local changed_count = 0
    local changed_seg = nil
    for _, seg in ipairs(lp5.segments) do
      if seg.before ~= seg.after then
        changed_count = changed_count + 1
        changed_seg = seg
      end
    end
    support.eq(changed_count, 1, "exactly one changed human segment after cancel+retry")
    support.eq(changed_seg.stage, "asr", "only changed segment is asr")
    support.eq(changed_seg.before, "用牛维姆测试取消重试", "scenario 5 asr before")
    support.eq(changed_seg.after, edited5, "scenario 5 asr after is human edit only")
    close_all_popups()

    -- 6. Target switch while agent polish running -> model text discarded, pre-polish text reopened.
    next_correct = { text = nil, applied = {}, suggestions = nil }
    local base6 = start_remote_transcribe("SLOWRES 切换目标前的原文")
    local pre_target_text = "SLOWRES 切换目标前的原文"
    local c6 = wait_confirm_text(pre_target_text, base6 + 1)
    local opts6 = confirm_opts(c6)
    local ctx6 = find_ctx_upvalue(opts6 and opts6.remote and opts6.remote.on_polish)
    support.truthy(ctx6 ~= nil and ctx6.target ~= nil, "captured confirm ctx for target switch test")
    focus(c6)
    settle(40)
    local cb6 = #compares
    keys("p")
    support.wait(function() return agent._pool_stats().running >= 1 end, 2000)
    ctx6.target = vim.tbl_extend("force", {}, ctx6.target, { surface_id = "switched-surface-2", label = "OtherTarget" })
    local c6_back = wait_confirm_text(pre_target_text, base6 + 1)
    support.truthy(c6_back ~= nil, "target switch reopens confirm with pre-polish text")
    settle(600)
    support.eq(#compares, cb6, "late result after target switch never opens compare")
    for _, req in ipairs(fd.requests) do
      support.truthy(not contains_str(req.opts.text, "SLOWOUT:"), "no cross-target delivery of stale model text")
    end
    close_all_popups()

    -- 7. Nonexistent agent bin through real _polish_vibe/provider -> pcall recovery reopens confirm text.
    next_correct = { text = nil, applied = {}, suggestions = nil }
    support.configure({ agent = base_agent_cfg(tmp_dir .. "/missing-agent-binary"), memory = { mode = "active", data_dir = tmp_dir .. "/mem" } })
    config_mod.get().deepseek.api_key = nil
    local base7 = start_remote_transcribe("二进制缺失时的原文")
    local c7 = wait_confirm_text("二进制缺失时的原文", base7 + 1)
    local opts7 = confirm_opts(c7)
    local ctx7 = find_ctx_upvalue(opts7 and opts7.remote and opts7.remote.on_polish)
    support.truthy(ctx7 ~= nil, "captured ctx7")
    local orig_sel = provider.select_provider_interactive
    provider.select_provider_interactive = function() return "agent" end
    local opened_before_7 = #opened
    local _msgs7, restore7 = support.capture_notify()
    local ok_pol7, err_pol7 = pcall(function()
      orch._polish_vibe("二进制缺失时的原文", { type = "cursor" }, {
        origin = ctx7.origin,
        confirm_ctx = ctx7,
        pre_polish_text = "二进制缺失时的原文",
        agent_window_key = "missing-bin-win",
      })
    end)
    provider.select_provider_interactive = orig_sel
    support.truthy(ok_pol7, "missing bin _polish_vibe does not crash: " .. tostring(err_pol7))
    local c7_back = wait_confirm_text("二进制缺失时的原文", opened_before_7 + 1)
    restore7()
    support.truthy(c7_back ~= nil, "sync missing bin error recovers pre-polish confirm text without crash")
    support.truthy(not ctx7.memory or not ctx7.memory:is_discarded(), "memory session survives missing bin recovery")
    close_all_popups()

    -- 8. Agent busy overflow in _polish_vibe restores pre-polish text in confirm.
    support.configure({ agent = base_agent_cfg(fake_bin, { max_parallel = 1, queue_limit = 0 }) })
    config_mod.get().deepseek.api_key = nil
    local bg_done = false
    local bg_job = agent.process_text("HANG background slot holder", {
      agent_window_key = "bg-slot-holder",
      on_success = function() bg_done = true end,
      on_error = function() bg_done = true end,
    })
    support.wait(function() return agent._pool_stats().running == 1 end, 2000)
    next_correct = { text = nil, applied = {}, suggestions = nil }
    local base8 = start_remote_transcribe("队列溢出保护的原文")
    local c8 = wait_confirm_text("队列溢出保护的原文", base8 + 1)
    local opts8 = confirm_opts(c8)
    local ctx8 = find_ctx_upvalue(opts8 and opts8.remote and opts8.remote.on_polish)
    local msgs, restore_notify = support.capture_notify()
    local opened_before_8 = #opened
    orch._polish_vibe("队列溢出保护的原文", { type = "cursor" }, {
      origin = ctx8.origin,
      confirm_ctx = ctx8,
      pre_polish_text = "队列溢出保护的原文",
      agent_window_key = "busy-confirm-window",
    })
    local c8_back = wait_confirm_text("队列溢出保护的原文", opened_before_8 + 1)
    restore_notify()
    support.truthy(c8_back ~= nil, "agent_busy overflow restores confirm text")
    support.truthy(not ctx8.memory or not ctx8.memory:is_discarded(), "agent_busy overflow keeps memory session alive")
    local found_busy_warn = false
    for _, m in ipairs(msgs) do if contains_str(m.msg, "busy") then found_busy_warn = true end end
    support.truthy(found_busy_warn, "busy warn notified")
    bg_job.cancel("sigterm")
    support.wait(function() return bg_done == true end, 2000)
    close_all_popups()
    support.configure({ agent = base_agent_cfg(fake_bin) })

    -- 9. Local polish accept pastes via apply_target for agent (no confirm_ctx).
    support.configure({ memory = { mode = "off" } })
    current_snapshot_target = nil
    focus_normal_origin()
    local origin_buf = make_origin()
    last_doubao_opts = nil
    local base_local = #opened
    orch.transcribe_wav(wav_path)
    support.wait(function() return last_doubao_opts ~= nil end, 2000)
    last_doubao_opts.on_final("本地润色起点", { duration = 0.5 })
    local lc = wait_confirm_text("本地润色起点", base_local + 1)
    focus(lc)
    settle(40)
    local lcb = #compares
    keys("p")
    support.wait(function() return #compares > lcb end, 4000)
    focus(compares[#compares].handle)
    settle(40)
    keys("<CR>")
    support.wait(function()
      local lines = vim.api.nvim_buf_get_lines(origin_buf, 0, -1, false)
      return contains_str(table.concat(lines, "\n"), "POLISHED:本地润色起点")
    end, 3000)
    close_all_popups()

    -- 9b. Remote-return accept records exactly one polish history item with Agent draft diagnostics.
    support.configure({
      agent = base_agent_cfg(fake_bin),
      memory = { mode = "active", data_dir = tmp_dir .. "/mem", context = { project = false, document = false, session = false } },
    })
    config_mod.get().deepseek.api_key = nil
    current_snapshot_target = vim.deepcopy(remote_target)
    provider.set_default_provider(nil)
    next_correct = { text = "DIAGOK 远端确认原文", applied = {}, suggestions = nil }
    local base9b = start_remote_transcribe("远端诊断原话")
    local c9b = wait_confirm_text("DIAGOK 远端确认原文", base9b + 1)
    support.truthy(c9b ~= nil, "remote diagnostic confirm opened")
    local history_mod = require("s2t.store.history")
    local hist_before_polish = #history_mod.list()
    focus(c9b)
    settle(40)
    local c9b_cmp = #compares
    keys("p")
    support.wait(function() return #compares > c9b_cmp end, 4000)
    local cmp9b = compares[#compares]
    support.truthy(cmp9b.opts.diagnostics ~= nil and cmp9b.opts.diagnostics.diagnostics ~= nil,
      "remote compare receives diagnostics summary")
    support.eq(cmp9b.opts.diagnostics.diagnostics.adopted, 1, "remote compare adopted count")
    support.eq(cmp9b.opts.diagnostics.tool_counts.search_requests, 1, "remote compare search_requests")
    focus(cmp9b.handle)
    settle(40)
    keys("<CR>")
    local expected9b = "润色后：DIAGOK 远端确认原文"
    local c9b_after = wait_confirm_text(expected9b, base9b + 1)
    support.truthy(c9b_after ~= nil, "remote compare accept reopens confirm with polished text")
    support.wait(function() return #history_mod.list() == hist_before_polish + 1 end, 2500)
    settle(60)
    local after_items = history_mod.list()
    support.eq(#after_items, hist_before_polish + 1, "remote-return accept writes exactly one polish history item")
    local polish_record = nil
    for _, it in ipairs(after_items) do
      if it.text == expected9b then polish_record = it end
    end
    support.truthy(polish_record ~= nil, "remote polish record text matches polished draft")
    support.eq(polish_record.provider, "agent", "remote polish record provider")
    support.truthy(not contains_str(polish_record.text, "搜索诊断"), "remote polish body excludes diagnostics")
    support.truthy(polish_record.metadata ~= nil and polish_record.metadata.polish_diagnostics ~= nil,
      "remote polish record stores diagnostics metadata")
    support.eq(polish_record.metadata.polish_diagnostics.adopted, 1, "remote polish metadata adopted")
    support.eq(polish_record.metadata.polish_diagnostics.tool_counts.search_requests, 1,
      "remote polish metadata search_requests")
    close_all_popups()

    -- 10. Local standalone polish error/cancel does not leak agent processes.
    support.wait(function()
      local st = agent._pool_stats()
      return st.running == 0 and st.active == 0
    end, 3000)
  end, debug.traceback)

  -- Outer harness cleanup (always restore patched state).
  close_all_popups()
  confirm_mod.open = saved.confirm_open
  compare_mod.open = saved.compare_open
  doubao.transcribe_wav = saved.transcribe_wav
  target_mod.snapshot = saved.snapshot
  target_mod.revalidate = saved.revalidate
  target_mod.preview = saved.preview
  target_mod.list_candidates = saved.list_candidates
  target_mod.release_auth = saved.release_auth
  provider.select_provider_interactive = saved.select_provider_interactive
  package.loaded["s2t.memory.client"] = real_client_loaded
  package.loaded["s2t.output.dispatch"] = real_dispatch_loaded
  provider.set_default_provider(nil)
  pcall(function()
    require("s2t.memory.context").clear_session_terms()
  end)
  agent._reset_for_test()
  support.configure({ memory = { mode = "off" }, agent = { enabled = false }, ai = { provider = nil } })
  config_mod.get().ai.provider = nil

  if not ok then
    error(err)
  end
  print(string.format("OK agent orchestrator integration section (pure_rewrite_ok=%s, cancel_recover_ms=%.1f)",
    tostring(pure_rewrite_ok), tostring(observed_cancel_ms)))
  _G.__S2T_TEST_AGENT_CANCEL_MS = observed_cancel_ms
end

local function test_real_binary()
  local real_bin = "/Users/pittcat/Dev/lua/s2t-agent/dist/s2t-agent"
  support.truthy(vim.fn.executable(real_bin) == 1, "compiled real s2t-agent binary is executable")

  support.configure({
    agent = base_agent_cfg(real_bin, { model = "deepseek-flash", timeout_ms = 15000 }),
    ai = { provider = "agent" },
    memory = { mode = "off" },
    deepseek = { enabled = false, api_key = nil },
  })
  config_mod.get().deepseek.api_key = nil
  provider.set_default_provider(nil)
  agent._reset_for_test()

  local r_fast = run_agent_once("继续", { agent_window_key = "real-fast-path", agent_entry = "confirm_local" }, 20000)
  support.truthy(r_fast.ok, "real binary fast-path succeeded: " .. tostring(r_fast.err))
  support.eq(r_fast.result.output_text, "继续", "real binary fast-path returns exact text")
  support.truthy(r_fast.result.tool_counts ~= nil and r_fast.result.tool_counts.model_requests == 0,
    "real binary fast-path made zero model requests (no key needed)")

  local env_dir = tmp_dir .. "/dotenv-cwd"
  vim.fn.mkdir(env_dir, "p")
  support.write_file(env_dir .. "/.env", "DEEPSEEK_API_KEY=sk-planted-dotenv-key-123456\nS2T_DEEPSEEK_API_KEY=sk-planted-dotenv-key-123456\n")
  local model_sentence = "这是一句需要模型润色的中文长句"
  local r_env = run_agent_once(model_sentence, {
    agent_window_key = "real-dotenv-immune",
    agent_cwd = env_dir,
  }, 20000)
  support.truthy(r_env.ok, "real binary without key returns conservative result frame")
  support.eq(r_env.result.output_text, model_sentence, "model auth failure keeps original text in result")
  support.truthy(has_degrade(r_env.result, "model_auth_error"),
    "planted .env was NOT loaded (degrade model_auth_error): " .. vim.inspect(r_env.result.degrade_codes))

  support.configure({ agent = { bin = "/nonexistent/s2t-agent-binary" } })
  local r_missing = run_agent_once("原始文本保持不变", { agent_window_key = "real-missing-bin" }, 5000)
  support.eq(r_missing.ok, false, "missing real binary path reports failure")

  support.wait(function()
    local st = agent._pool_stats()
    return st.running == 0 and st.active == 0 and st.open_handles == 0
  end, 5000)
  agent._reset_for_test()
  support.configure({ agent = { enabled = false }, ai = { provider = nil } })
  config_mod.get().ai.provider = nil
  print("OK real binary joint offline smoke section")
end

local function main()
  test_config_and_provider()
  test_agent_direct()
  test_context_and_fixtures()
  test_orchestrator_integration()
  test_real_binary()
end

local ok, err = xpcall(main, debug.traceback)
agent._reset_for_test()
support.configure({ memory = { mode = "off" }, agent = { enabled = false }, ai = { provider = nil } })
config_mod.get().ai.provider = nil
pcall(function()
  vim.fn.delete(tmp_dir, "rf")
end)
if not ok then
  error(err)
end
local cancel_ms = _G.__S2T_TEST_AGENT_CANCEL_MS or -1
_G.__S2T_TEST_AGENT_CANCEL_MS = nil
print(string.format("PASS tests/agent_spec.lua (cancel_recover_ms=%.1f)", cancel_ms))
