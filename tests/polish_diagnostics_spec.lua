local support = dofile("tests/support.lua")
assert(support.ensure_nui(), "nui.nvim is required for polish diagnostics integration tests")
vim.env.S2T_CONFIG_TEST_ISOLATED = "1"

local uv = vim.uv or vim.loop
local agent = require("s2t.ai.agent")
local provider = require("s2t.ai.provider")
local config_mod = require("s2t.config")
local orch = require("s2t.core.orchestrator")
local pd = require("s2t.core.polish_diagnostics")
local history = require("s2t.store.history")

local FAKE_DIAG = [[#!/usr/bin/env python3
import sys, os, json, time, select, fcntl

HERE = os.path.dirname(os.path.abspath(__file__))
EVENTS = os.path.join(HERE, "diag-events.jsonl")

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

def emit_result(start, text_out, extra=None):
    res = {
        "v": 1, "type": "result",
        "request_id": start["request_id"], "revision": start["revision"],
        "target_id": start["target_id"], "text": text_out,
        "model": "fake-diag-model",
        "degrade_codes": [],
        "tool_counts": {"model_requests": 1, "context_requests": 0, "search_requests": 0, "rejected_tool_calls": 0},
        "usage": {"input_tokens": 1, "output_tokens": 2},
    }
    if isinstance(extra, dict):
        for k, v in extra.items():
            if v is None:
                res.pop(k, None)
            else:
                res[k] = v
    emit(res)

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
    log_event({"event": "start", "msg": start, "mono": time.monotonic()})

    if "MALFORMED" in text:
        # Wrong target, stale revision and unknown stage must be ignored; the valid one is accepted.
        emit({"v": 1, "type": "progress", "request_id": rid, "revision": rev, "target_id": tid + "-wrong", "stage": "searching"})
        emit({"v": 1, "type": "progress", "request_id": rid, "revision": rev + 5, "target_id": tid, "stage": "searching"})
        emit({"v": 1, "type": "progress", "request_id": rid, "revision": rev, "target_id": tid, "stage": "bogus_stage"})
        emit({"v": 1, "type": "progress", "request_id": rid, "revision": rev, "target_id": tid, "stage": "searching"})
        emit_result(start, "合法正文：" + text, {
            "tool_counts": {"search_requests": 1, "model_requests": -5, "rejected_tool_calls": "x"},
            "degrade_codes": ["search_timeout", "private_code", "network"],
            "prompt_version": "P5-T1",
            "usage": {"input_tokens": 3, "output_tokens": 4, "secret": "x"},
            "diagnostics": {
                "search_authorized": True, "candidates": "many", "verified": -1, "adopted": -3,
                "blocked_reasons": ["search_timeout", "raw private query text", "unknown_code"],
                "review_status": "evil", "fallback": "weird", "elapsed_ms": -1, "extra_secret": "hidden",
            },
        })
        sys.exit(0)

    if "LEGACY" in text:
        # Old Agent: progress without identity, result without diagnostics extension.
        emit({"v": 1, "type": "progress", "request_id": "foreign", "stage": "searching"})
        emit({"v": 1, "type": "progress", "request_id": rid, "stage": "searching"})
        time.sleep(0.02)
        emit_result(start, "旧版润色：" + text, {
            "tool_counts": {"search_requests": 1, "model_requests": 1},
            "degrade_codes": [],
            "prompt_version": "P4-R1",
            "diagnostics": None,
        })
        sys.exit(0)

    if "DIAGOK" in text:
        emit({"v": 1, "type": "progress", "request_id": rid, "revision": rev, "target_id": tid, "stage": "searching"})
        emit({"v": 1, "type": "progress", "request_id": rid, "revision": rev, "target_id": tid, "stage": "composing"})
        time.sleep(0.03)
        emit_result(start, "润色后：" + text, {
            "tool_counts": {"model_requests": 2, "context_requests": 0, "search_requests": 1, "rejected_tool_calls": 0},
            "degrade_codes": [],
            "prompt_version": "P5-R1",
            "usage": {"input_tokens": 10, "output_tokens": 5},
            "diagnostics": {
                "search_authorized": True, "candidates": 2, "verified": 1, "adopted": 1,
                "blocked_reasons": [], "review_status": "passed", "fallback": "none", "elapsed_ms": 42,
            },
        })
        sys.exit(0)

    if "HOLD" in text:
        time.sleep(0.5)
        emit_result(start, "HOLD完成：" + text)
        sys.exit(0)

    if "QUEUED" in text:
        emit({"v": 1, "type": "progress", "request_id": rid, "revision": rev, "target_id": tid, "stage": "searching"})
        time.sleep(2.0)
        emit_result(start, "QUEUED完成：" + text)
        sys.exit(0)

    if "OLD" in text:
        time.sleep(0.35)
        emit_result(start, "OLD完成：" + text)
        sys.exit(0)

    if "LATERES" in text:
        time.sleep(0.25)
        emit_result(start, "LATE完成：" + text)
        sys.exit(0)

    if "CANCEL" in text:
        deadline = time.monotonic() + 0.5
        while time.monotonic() < deadline:
            raw = reader.read_line(0.05)
            if raw is None:
                continue
            if raw == b"":
                break
            try:
                m = json.loads(raw.decode("utf-8"))
            except Exception:
                continue
            if isinstance(m, dict) and m.get("type") == "cancel":
                # Deliberately emit a late result after cancellation.
                emit_result(start, "取消后迟到：" + text)
                sys.exit(0)
        emit_result(start, "未取消完成：" + text)
        sys.exit(0)

    emit_result(start, "通用：" + text)
    sys.exit(0)

if __name__ == "__main__":
    main()
]]

local tmp_dir = vim.fn.tempname()
vim.fn.mkdir(tmp_dir, "p")
local fake_bin = tmp_dir .. "/fake_diag_agent.py"
local events_file = tmp_dir .. "/diag-events.jsonl"
support.write_file(fake_bin, FAKE_DIAG)
assert(vim.fn.setfperm(fake_bin, "rwxr-xr-x") == 1)
local cfg_seq = 0

local function clear_events()
  local fd = io.open(events_file, "w")
  if fd then
    fd:close()
  end
end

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
        table.insert(out, decoded)
      end
    end
  end
  return out
end

local function start_messages()
  local out = {}
  for _, ev in ipairs(read_events()) do
    if ev.event == "start" then
      table.insert(out, ev.msg)
    end
  end
  return out
end

local function configure_agent(extra)
  cfg_seq = cfg_seq + 1
  local base = {
    paths = {
      base_dir = tmp_dir,
      history_file = tmp_dir .. "/history-" .. tostring(cfg_seq) .. ".json",
    },
    agent = {
      enabled = true,
      bin = fake_bin,
      timeout_ms = 4000,
      max_parallel = 2,
      queue_limit = 4,
      search = true,
      context = { model_context = false, memory_terms_model = false, kinds = {} },
    },
    ai = { provider = "agent" },
    deepseek = { enabled = false, api_key = nil },
    memory = { mode = "off" },
  }
  local merged = vim.tbl_deep_extend("force", base, extra or {})
  if not (extra and extra.paths and extra.paths.history_file) then
    merged.paths.history_file = base.paths.history_file
  end
  if not (extra and extra.paths and extra.paths.base_dir) then
    merged.paths.base_dir = base.paths.base_dir
  end
  support.configure(merged)
  config_mod.get().ai.provider = "agent"
  config_mod.get().deepseek.api_key = nil
  provider.set_default_provider(nil)
end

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

local function contains(haystack, needle)
  return type(haystack) == "string" and haystack:find(needle, 1, true) ~= nil
end

local function list_contains(list, needle)
  for _, line in ipairs(list or {}) do
    if contains(line, needle) then
      return true
    end
  end
  return false
end

local function read_fixture(name)
  local path = "/Users/pittcat/Dev/lua/s2t-agent/tests/fixtures/jsonl/" .. name
  local raw = support.read_file(path)
  support.truthy(type(raw) == "string", "fixture readable: " .. name)
  local ok, decoded = pcall(vim.json.decode, raw)
  support.truthy(ok and type(decoded) == "table", "fixture valid JSON: " .. name)
  return decoded
end

local function test_agent_progress_and_result_sanitize()
  configure_agent()
  agent._reset_for_test()
  clear_events()

  local progress = {}
  local done, result, err = false, nil, nil
  agent.process_text("MALFORMED 原文", {
    agent_window_key = "pd-malformed",
    on_progress = function(info)
      table.insert(progress, info)
    end,
    on_success = function(r)
      done = true
      result = r
    end,
    on_error = function(e)
      done = true
      err = e
    end,
  })
  support.wait(function()
    return done
  end, 3000)
  support.truthy(err == nil, "malformed optional fields do not fail the task")
  support.eq(result.output_text, "合法正文：MALFORMED 原文", "valid body text still delivered")
  support.eq(result.tool_counts, { search_requests = 1 }, "only non-negative integer tool counts survive")
  support.eq(result.degrade_codes, { "search_timeout" }, "unknown degrade codes are dropped")
  support.eq(result.usage, { input_tokens = 3, output_tokens = 4 }, "usage sanitized to non-negative integers")
  support.eq(result.prompt_version, "P5-T1", "prompt version kept")
  support.truthy(type(result.diagnostics) == "table", "valid diagnostic fields survive")
  support.eq(result.diagnostics.search_authorized, true, "boolean search_authorized kept")
  support.eq(result.diagnostics.adopted, nil, "negative adopted dropped")
  support.eq(result.diagnostics.verified, nil, "negative verified dropped")
  support.eq(result.diagnostics.candidates, nil, "non-numeric candidates dropped")
  support.eq(result.diagnostics.blocked_reasons, { "search_timeout" }, "only whitelisted reason enums kept")
  support.eq(result.diagnostics.review_status, nil, "unknown review enum dropped")
  support.eq(result.diagnostics.fallback, nil, "unknown fallback enum dropped")
  support.eq(result.diagnostics.elapsed_ms, nil, "negative elapsed dropped")
  support.eq(result.diagnostics.extra_secret, nil, "unknown diagnostic fields dropped")
  support.eq(#progress, 1, "wrong target, stale revision and unknown stage progress ignored")
  local starts = start_messages()
  support.eq(#starts, 1, "one start captured")
  support.eq(progress[1].stage, "searching", "valid searching progress delivered")
  support.eq(progress[1].revision, starts[1].revision, "progress delivered with current revision")
  support.eq(progress[1].target_id, starts[1].target_id, "progress delivered with current target")

  -- Legacy Agent: progress carries only request_id; result lacks diagnostics.
  progress = {}
  done, result, err = false, nil, nil
  agent._reset_for_test()
  agent.process_text("LEGACY 原文", {
    agent_window_key = "pd-legacy",
    on_progress = function(info)
      table.insert(progress, info)
    end,
    on_success = function(r)
      done = true
      result = r
    end,
    on_error = function(e)
      done = true
      err = e
    end,
  })
  support.wait(function()
    return done
  end, 3000)
  support.truthy(err == nil, "legacy result succeeds")
  support.eq(result.output_text, "旧版润色：LEGACY 原文", "legacy result text delivered")
  support.eq(result.diagnostics, nil, "legacy result has no diagnostics")
  support.eq(result.tool_counts, { search_requests = 1, model_requests = 1 }, "legacy tool counts preserved")
  support.eq(result.degrade_codes, {}, "legacy degrade codes preserved")
  support.eq(#progress, 1, "foreign legacy progress ignored; active legacy progress accepted")
  support.eq(progress[1].stage, "searching", "legacy progress stage delivered")
  support.eq(progress[1].revision, nil, "legacy progress does not invent revision")
  support.eq(progress[1].target_id, nil, "legacy progress does not invent target")
  local summary = pd.from_result(result)
  support.truthy(summary ~= nil, "legacy summary built from tool counts")
  support.eq(summary.diagnosed, false, "legacy summary diagnosed=false")
  support.eq(summary.diagnostics, nil, "legacy summary has no diagnostics table")
  local kind, line = pd.classify(summary)
  support.eq(kind, "attempted_unknown", "legacy search attempt classified as unknown verification/adoption")
  support.truthy(contains(line, "已尝试 1 次") and contains(line, "未知"), "legacy classification stays honest")
  support.truthy(not contains(line, "已采用"), "legacy classification never claims adoption")
  local lines = pd.lines(summary)
  support.truthy(list_contains(lines, "扩展诊断：缺失（旧版 Agent 或未提供）"), "legacy details show missing extension")
  support.truthy(list_contains(lines, "核验数 / 采用数 / 复核 / 授权：未知"), "legacy details show unknown adoption")
  support.truthy(list_contains(lines, "统计对应 Agent 草稿"), "details note draft statistics")

  -- Cancelled job: a late result must not pollute callbacks.
  done, result, err = false, nil, nil
  local cancelled_err = nil
  local success_called = false
  local job = agent.process_text("CANCEL 原文", {
    agent_window_key = "pd-cancel",
    on_success = function(r)
      success_called = true
      done = true
      result = r
    end,
    on_error = function(e)
      done = true
      cancelled_err = e
    end,
  })
  settle(50)
  job.cancel("sigterm")
  support.wait(function()
    return done
  end, 2000)
  settle(350)
  support.eq(cancelled_err, "cancelled", "cancel reports cancelled")
  support.eq(success_called, false, "late result after cancel never calls on_success")
  support.eq(result, nil, "late result after cancel does not deliver text")

  -- Consecutive supersede in the same window keeps only the newest task.
  local old_done, old_success, old_error = false, false, nil
  local new_done, new_result, new_error = false, nil, nil
  clear_events()
  agent.process_text("OLD 原文", {
    agent_window_key = "pd-supersede",
    on_success = function()
      old_done = true
      old_success = true
    end,
    on_error = function(e)
      old_done = true
      old_error = e
    end,
  })
  settle(30)
  agent.process_text("DIAGOK 新原文", {
    agent_window_key = "pd-supersede",
    on_success = function(r)
      new_done = true
      new_result = r
    end,
    on_error = function(e)
      new_done = true
      new_error = e
    end,
  })
  support.wait(function()
    return new_done
  end, 3000)
  settle(450)
  support.truthy(new_error == nil, "new task succeeds")
  support.eq(new_result.output_text, "润色后：DIAGOK 新原文", "new task delivers own text")
  support.eq(old_success, false, "superseded task never calls on_success")
  support.eq(old_done, false, "superseded task never invokes callbacks")

  agent._reset_for_test()
  print("OK polish diagnostics agent progress/result section")
end

local function test_queue_deadline_and_search_progress()
  configure_agent({
    agent = { timeout_ms = 1600, max_parallel = 1, queue_limit = 4 },
  })
  agent._reset_for_test()
  clear_events()

  local hold_done, hold_err, hold_result = false, nil, nil
  agent.process_text("HOLD 占位", {
    agent_window_key = "pd-q-hold",
    on_success = function(r)
      hold_done = true
      hold_result = r
    end,
    on_error = function(e)
      hold_done = true
      hold_err = e
    end,
  })
  local t0 = uv.hrtime() / 1e6
  local q_done, q_err, q_result = false, nil, nil
  local q_progress = {}
  agent.process_text("QUEUED 排队", {
    agent_window_key = "pd-q-wait",
    on_progress = function(info)
      table.insert(q_progress, info)
    end,
    on_success = function(r)
      q_done = true
      q_result = r
    end,
    on_error = function(e)
      q_done = true
      q_err = e
    end,
  })
  support.wait(function()
    return q_done
  end, 4000)
  local elapsed = (uv.hrtime() / 1e6) - t0
  support.wait(function()
    return hold_done
  end, 1000)
  support.truthy(hold_err == nil, "first task completes")
  support.eq(hold_result.output_text, "HOLD完成：HOLD 占位", "first task output")
  support.eq(q_err, "agent_timeout", "queued task times out on total deadline")
  support.eq(q_result, nil, "timed out queued task has no result")
  support.truthy(elapsed < 1900, "queued timeout uses original total deadline, not reset by progress: " .. tostring(elapsed))
  support.truthy(elapsed > 1200, "queued timeout still waits for remaining budget: " .. tostring(elapsed))
  support.truthy(#q_progress >= 1 and q_progress[1].stage == "searching",
    "searching progress delivered for queued task")
  local queued_start = nil
  for _, msg in ipairs(start_messages()) do
    if contains(msg.text, "QUEUED") then
      queued_start = msg
    end
  end
  support.truthy(queued_start ~= nil, "queued task start captured")
  support.truthy(queued_start.timeout_ms < 1500,
    "queue wait deducted from timeout_ms: " .. tostring(queued_start.timeout_ms))
  support.truthy(queued_start.timeout_ms > 300,
    "remaining timeout_ms is positive: " .. tostring(queued_start.timeout_ms))

  agent._reset_for_test()
  print("OK polish diagnostics queue deadline/search progress section")
end

local function test_protocol_fixtures_and_metadata()
  local progress_new = read_fixture("polish-progress-searching.json")
  local progress_old = read_fixture("polish-progress-legacy.json")
  local result_new = read_fixture("polish-result-diagnostics.json")
  local result_old = read_fixture("polish-result-legacy.json")
  support.eq(progress_new.type, "progress", "new progress fixture type")
  support.eq(progress_new.stage, "searching", "new progress fixture stage")
  support.truthy(progress_new.revision ~= nil and progress_new.target_id ~= nil, "new progress fixture identity present")
  support.eq(progress_old.revision, nil, "legacy progress fixture has no revision")
  support.eq(progress_old.target_id, nil, "legacy progress fixture has no target_id")

  local new_summary = pd.from_result(result_new)
  support.truthy(new_summary ~= nil and new_summary.diagnosed == true, "new result fixture produces diagnostics summary")
  support.eq(new_summary.diagnostics.adopted, 1, "new result fixture adopted=1")
  support.eq(new_summary.tool_counts.search_requests, 1, "new result fixture search_requests=1")
  support.eq(new_summary.prompt_version, "P5-R1", "new result fixture prompt version")
  local kind = pd.classify(new_summary)
  support.eq(kind, "adopted", "new result fixture classified adopted")

  local old_summary = pd.from_result(result_old)
  support.truthy(old_summary ~= nil, "legacy result fixture produces summary")
  support.eq(old_summary.diagnosed, false, "legacy result fixture has no diagnostics")
  support.eq(old_summary.tool_counts.search_requests, 1, "legacy result fixture search_requests preserved")
  support.eq(pd.classify(old_summary), "attempted_unknown", "legacy fixture adoption unknown")

  -- History metadata round-trip and malformed storage rejection.
  local meta = pd.to_history_metadata(new_summary)
  support.eq(meta.version, 1, "history metadata version")
  support.eq(meta.adopted, 1, "history metadata adopted")
  local restored = pd.from_history_metadata(meta)
  support.eq(pd.classify(restored), "adopted", "history metadata round-trip keeps adopted")
  support.eq(pd.from_history_metadata({ version = 1, diagnosed = true, adopted = -4 }), nil,
    "malformed stored metadata rejected to unknown")
  support.eq(pd.from_result({ original_text = "a", output_text = "b", model = "deepseek-chat" }), nil,
    "other provider result has no agent diagnostics")
  local unknown_lines = pd.lines(nil)
  support.truthy(list_contains(unknown_lines, "未知"), "missing diagnostics render as unknown")
  support.truthy(list_contains(unknown_lines, "不得据此推断"), "unknown summary forbids false conclusions")
  support.truthy(not list_contains(unknown_lines, "搜索：已尝试"), "unknown summary never claims attempts")
  support.truthy(not list_contains(unknown_lines, "采用数："), "unknown summary never claims adoption")
  support.truthy(not list_contains(unknown_lines, "未授权"), "unknown summary never claims authorization state")
  support.eq(pd.short_summary(nil), nil, "unknown summary has no short summary")
  print("OK polish diagnostics fixtures/metadata section")
end

local function test_orchestrator_searching_status()
  configure_agent()
  agent._reset_for_test()
  clear_events()
  provider.set_default_provider(nil)
  local compare_mod = require("s2t.ui.nui.compare")
  local saved_open = compare_mod.open
  local compares = {}
  local status_entries = {}
  local old_status = package.loaded["s2t.ui.nui.status"]
  package.loaded["s2t.ui.nui.status"] = {
    open = function(opts)
      local entry = { opts = opts, statuses = {}, closed = false }
      table.insert(status_entries, entry)
      return {
        set_status = function(msg)
          table.insert(entry.statuses, msg)
        end,
        set_body = function() end,
        close = function()
          entry.closed = true
        end,
      }
    end,
  }
  compare_mod.open = function(opts)
    local handle = saved_open(opts)
    table.insert(compares, { handle = handle, opts = opts })
    return handle
  end
  local ok, err = xpcall(function()
    local buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "DIAGOK 搜索状态" })
    local base = #compares
    orch._polish_vibe("DIAGOK 搜索状态", { type = "line", bufnr = buf, row = 0 }, {
      agent_window_key = "pd-status-window",
    })
    support.wait(function()
      return #compares > base
    end, 4000)
    local saw_searching = false
    for _, entry in ipairs(status_entries) do
      for _, status in ipairs(entry.statuses) do
        if status == "Searching…" then
          saw_searching = true
        end
      end
    end
    support.truthy(saw_searching, "orchestrator updates status to Searching… on searching progress")
    support.truthy(#status_entries >= 1 and status_entries[#status_entries].closed,
      "status popup closed before compare opened")
    local cmp = compares[#compares]
    support.eq(cmp.opts.diagnostics.diagnostics.adopted, 1, "diagnostics delivered after searching progress")
  end, debug.traceback)
  compare_mod.open = saved_open
  package.loaded["s2t.ui.nui.status"] = old_status
  for _, item in ipairs(compares) do
    pcall(item.handle.close)
  end
  settle(40)
  agent._reset_for_test()
  if not ok then
    error(err)
  end
  print("OK polish diagnostics searching status section")
end

local function test_compare_ui_and_history_accept()
  configure_agent()
  agent._reset_for_test()
  clear_events()
  provider.set_default_provider(nil)

  local compare_mod = require("s2t.ui.nui.compare")
  local saved_compare_open = compare_mod.open
  local compares = {}
  compare_mod.open = function(opts)
    local handle = saved_compare_open(opts)
    table.insert(compares, { handle = handle, opts = opts })
    return handle
  end

  local orig_columns, orig_lines = vim.o.columns, vim.o.lines
  local ok, err = xpcall(function()
    -- Narrow window with long Chinese line: hints/title/body preserved, diagnostics on demand.
    vim.o.columns = 46
    vim.o.lines = 16
    local buf = vim.api.nvim_get_current_buf()
    local long_text = "DIAGOK 请把 RISC-V 在 MCU、CPU、GPU 和 HPC 上的适用范围以及 2025 年出货量说明清楚，保留所有数字和原问题？"
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { long_text })
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    local base = #compares
    orch._polish_vibe(long_text, { type = "line", bufnr = buf, row = 0 }, {
      agent_window_key = "pd-compare-ui",
    })
    support.wait(function()
      return #compares > base
    end, 4000)
    local cmp = compares[#compares]
    support.truthy(cmp.handle ~= nil, "compare opened")
    local expected_body = "润色后：" .. long_text
    support.truthy(cmp.opts.result_title ~= nil
      and contains(cmp.opts.result_title, "Enter accept, y copy, q cancel"),
      "narrow-window title keeps original key hints")
    support.eq(cmp.opts.diagnostics.diagnostics.adopted, 1, "compare receives sanitized diagnostics")
    support.eq(cmp.opts.diagnostics.tool_counts.search_requests, 1, "compare receives search_requests")
    focus(cmp.handle)
    settle(40)
    local result_buf = vim.api.nvim_get_current_buf()
    local body_before = vim.api.nvim_buf_get_lines(result_buf, 0, -1, false)
    support.eq(table.concat(body_before, "\n"), expected_body, "compare body starts as model draft")

    keys("d")
    settle(60)
    support.eq(cmp.handle.is_diagnostics_open(), true, "d opens diagnostics")
    local diag_win = cmp.handle.diagnostics_winid()
    support.truthy(diag_win ~= nil and vim.api.nvim_win_is_valid(diag_win), "diagnostics window exists")
    support.eq(vim.api.nvim_get_current_win(), cmp.handle.winid, "focus stays in result window when diagnostics shown")
    support.eq(table.concat(vim.api.nvim_buf_get_lines(result_buf, 0, -1, false), "\n"), expected_body,
      "diagnostics never modify result body")
    local diag_buf = vim.api.nvim_win_get_buf(diag_win)
    support.truthy(diag_buf ~= result_buf, "diagnostics uses a separate read-only buffer")
    support.eq(vim.api.nvim_get_option_value("modifiable", { buf = diag_buf }), false,
      "diagnostics buffer is read-only")
    local diag_lines = vim.api.nvim_buf_get_lines(diag_buf, 0, -1, false)
    support.truthy(list_contains(diag_lines, "搜索：已尝试；已采用 1 处"), "diagnostics show adopted classification")
    support.truthy(list_contains(diag_lines, "搜索请求（执行器调用）：1 次"), "diagnostics show executor search calls")
    support.truthy(list_contains(diag_lines, "采用数：1"), "diagnostics show adopted count")
    support.truthy(list_contains(diag_lines, "统计对应 Agent 草稿"), "diagnostics note stats correspond to Agent draft")

    -- Copy copies body only, never diagnostics.
    vim.fn.setreg("+", "")
    keys("y")
    settle(30)
    support.eq(vim.fn.getreg("+"), expected_body, "copy y copies body only")
    support.truthy(not contains(vim.fn.getreg("+"), "搜索诊断"), "clipboard excludes diagnostics")

    keys("d")
    settle(60)
    support.eq(cmp.handle.is_diagnostics_open(), false, "second d closes diagnostics")
    support.truthy(cmp.handle.diagnostics_winid() == nil, "diagnostics window closed")
    support.truthy(vim.api.nvim_win_is_valid(cmp.handle.winid), "result window survives closing diagnostics")
    focus(cmp.handle)
    settle(20)

    -- Tab switch while diagnostics open must not corrupt compare or diagnostics toggle state.
    keys("d")
    settle(50)
    local tab_here = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabnew")
    local tab_other = vim.api.nvim_get_current_tabpage()
    settle(60)
    vim.api.nvim_set_current_tabpage(tab_here)
    settle(60)
    support.truthy(vim.api.nvim_win_is_valid(cmp.handle.winid), "compare survives cross-tab switch")
    focus(cmp.handle)
    settle(20)
    keys("d")
    settle(50)
    support.eq(cmp.handle.is_diagnostics_open(), false, "diagnostics still toggle after tab switch")
    if vim.api.nvim_tabpage_is_valid(tab_other) then
      vim.api.nvim_set_current_tabpage(tab_other)
      vim.cmd("tabclose")
    end
    if vim.api.nvim_tabpage_is_valid(tab_here) then
      vim.api.nvim_set_current_tabpage(tab_here)
    end
    settle(40)
    focus(cmp.handle)
    settle(20)

    -- Cancel adds no history.
    local hist_before = #history.list()
    keys("q")
    support.wait(function()
      return not vim.api.nvim_win_is_valid(cmp.handle.winid)
    end, 1000)
    settle(60)
    support.eq(#history.list(), hist_before, "cancel adds no history")
    support.truthy(not vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1]:find("润色后：", 1, true),
      "cancel keeps original buffer line")

    -- Accept after user edit: history body has user edit; stats remain Agent draft stats.
    base = #compares
    orch._polish_vibe(long_text, { type = "line", bufnr = buf, row = 0 }, {
      agent_window_key = "pd-compare-accept",
    })
    support.wait(function()
      return #compares > base
    end, 4000)
    cmp = compares[#compares]
    focus(cmp.handle)
    settle(40)
    result_buf = vim.api.nvim_get_current_buf()
    local agent_draft = table.concat(vim.api.nvim_buf_get_lines(result_buf, 0, -1, false), "\n")
    local user_edited = agent_draft .. " [用户编辑]"
    vim.api.nvim_buf_set_lines(result_buf, 0, -1, false, { user_edited })
    keys("<CR>")
    support.wait(function()
      local line = vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1]
      return line == user_edited
    end, 3000)
    settle(60)
    local items = history.list()
    support.eq(#items, hist_before + 1, "accept writes exactly one polish history record")
    local item = items[1]
    support.eq(item.text, user_edited, "history text follows accepted user edit")
    support.truthy(not contains(item.text, "搜索诊断"), "history body excludes diagnostics")
    support.eq(item.provider, "agent", "history provider agent")
    local stored = item.metadata and item.metadata.polish_diagnostics
    support.truthy(type(stored) == "table", "history stores polish_diagnostics metadata")
    support.eq(stored.version, 1, "stored metadata version")
    support.eq(stored.diagnosed, true, "stored metadata diagnosed")
    support.eq(stored.search_authorized, true, "stored metadata search_authorized")
    support.eq(stored.candidates, 2, "stored metadata candidates")
    support.eq(stored.verified, 1, "stored metadata verified")
    support.eq(stored.adopted, 1, "stored metadata adopted")
    support.eq(stored.review_status, "passed", "stored metadata review")
    support.eq(stored.fallback, "none", "stored metadata fallback")
    support.eq(stored.elapsed_ms, 42, "stored metadata elapsed")
    support.eq(stored.tool_counts.search_requests, 1, "stored metadata search_requests")
    support.eq(stored.tool_counts.model_requests, 2, "stored metadata model_requests")
    support.eq(stored.degrade_codes, {}, "stored metadata degrade codes")
    support.eq(stored.prompt_version, "P5-R1", "stored metadata prompt version")
    local preview_summary = pd.from_history_metadata(stored)
    support.eq(preview_summary.diagnostics.adopted, 1, "history metadata stays Agent draft stats after user edit")

    -- Legacy Agent (new plugin + old Agent): preview opens, unknown adoption shown honestly.
    base = #compares
    local legacy_text = "LEGACY 旧 Agent 原文"
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { legacy_text })
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    orch._polish_vibe(legacy_text, { type = "line", bufnr = buf, row = 0 }, {
      agent_window_key = "pd-compare-legacy",
    })
    support.wait(function()
      return #compares > base
    end, 4000)
    local leg = compares[#compares]
    support.eq(leg.opts.diagnostics.diagnostics, nil, "legacy compare has no diagnostics extension")
    support.eq(leg.opts.diagnostics.tool_counts.search_requests, 1, "legacy compare keeps search attempts")
    focus(leg.handle)
    settle(40)
    keys("d")
    settle(60)
    local leg_diag_win = leg.handle.diagnostics_winid()
    support.truthy(leg_diag_win ~= nil, "legacy diagnostics opens without error (AE6)")
    local leg_lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(leg_diag_win), 0, -1, false)
    support.truthy(list_contains(leg_lines, "搜索：已尝试 1 次；核验与采用情况未知"), "AE6 legacy classification")
    support.truthy(list_contains(leg_lines, "扩展诊断：缺失（旧版 Agent 或未提供）"), "AE6 missing extension explained")
    support.truthy(list_contains(leg_lines, "核验数 / 采用数 / 复核 / 授权：未知"), "AE6 adoption unknown")
    support.truthy(not list_contains(leg_lines, "已采用"), "AE6 never claims adoption")
    keys("d")
    settle(30)
    keys("<CR>")
    support.wait(function()
      return #history.list() == hist_before + 2
    end, 3000)
    settle(40)
    local leg_item = history.list()[1]
    support.eq(leg_item.metadata.polish_diagnostics.tool_counts.search_requests, 1,
      "legacy accepted history keeps search_requests")
    support.eq(leg_item.metadata.polish_diagnostics.adopted, nil,
      "legacy accepted history does not invent adopted")

    -- Compare with diagnostics=nil (other provider/no diagnostics) has no false conclusions.
    local nil_handle = saved_compare_open({
      original_title = " Original ",
      result_title = " Result - DeepSeek (Enter accept, y copy, q cancel) ",
      original = "原文",
      result = "其他 provider 结果",
      enter = true,
      diagnostics = nil,
      on_accept = function() end,
      on_cancel = function() end,
    })
    focus(nil_handle)
    settle(40)
    keys("d")
    settle(60)
    local nil_diag_win = nil_handle.diagnostics_winid()
    support.truthy(nil_diag_win ~= nil, "compare handles nil diagnostics")
    local nil_lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(nil_diag_win), 0, -1, false)
    support.truthy(list_contains(nil_lines, "诊断：未知"), "nil diagnostics shows unknown")
    support.truthy(not list_contains(nil_lines, "搜索：已尝试"), "nil diagnostics never claims attempts")
    support.truthy(not list_contains(nil_lines, "采用数："), "nil diagnostics never claims adoption")
    support.truthy(not list_contains(nil_lines, "未授权"), "nil diagnostics never claims authorization")
    nil_handle.close()
    settle(40)

    -- History UI summaries/previews/copy stay separate from body and handle old/other-provider records.
    local old_agent = history.add({
      text = "旧版 Agent 正文",
      provider = "agent",
      task_type = "vibe coding",
      metadata = { model = "m", polish_diagnostics = { version = 1, diagnosed = false, tool_counts = { search_requests = 1 } } },
    })
    local no_meta = history.add({
      text = "无诊断旧记录",
      provider = "agent",
      task_type = "vibe coding",
      metadata = { model = "m" },
    })
    local other_provider = history.add({
      text = "其他 provider 正文",
      provider = "deepseek",
      task_type = "vibe coding",
      metadata = nil,
    })
    local accepted_item = history.list()[1]
    -- Pick the accepted item by matching its text, since insertion order under equal timestamps is not guaranteed.
    local accepted_id = nil
    for _, it in ipairs(history.list()) do
      if it.text == user_edited then
        accepted_id = it.id
      end
    end
    support.truthy(accepted_id ~= nil, "accepted item present in history store")
    support.truthy(accepted_item ~= nil, "history list non-empty")

    local old_fzf = package.loaded["fzf-lua"]
    local old_history_ui = package.loaded["s2t.ui.fzf.history"]
    local captured = nil
    package.loaded["fzf-lua"] = {
      fzf_exec = function(lines, opts)
        captured = { lines = lines, opts = opts }
      end,
    }
    package.loaded["s2t.ui.fzf.history"] = nil
    local history_ui = require("s2t.ui.fzf.history")
    local ui_ok, ui_err = xpcall(function()
      history_ui.show()
      support.truthy(captured ~= nil, "history UI invoked fzf")
      local line_for = {}
      for _, line in ipairs(captured.lines) do
        local id = line:match("^(.-)\t")
        if id then
          line_for[id] = line
        end
      end
      local accepted_line = line_for[accepted_id]
      support.truthy(accepted_line ~= nil, "accepted history line rendered")
      support.truthy(contains(accepted_line, "搜索 1 次，采用 1"), "accepted summary reflects Agent draft stats")
      local old_line = line_for[old_agent.id]
      support.truthy(old_line ~= nil, "legacy agent line rendered")
      support.truthy(contains(old_line, "搜索 1 次"), "legacy summary shows search attempts")
      support.truthy(not contains(old_line, "采用 0"), "legacy summary does not invent adoption")
      local no_meta_line = line_for[no_meta.id]
      support.truthy(no_meta_line ~= nil and not contains(no_meta_line, "搜索"), "no-metadata record has no summary")
      local other_line = line_for[other_provider.id]
      support.truthy(other_line ~= nil and not contains(other_line, "搜索"), "other provider record has no summary")

      local accepted_preview = captured.opts.preview({ accepted_line })
      support.truthy(accepted_preview:find(user_edited, 1, true) == 1,
        "preview starts with accepted body including user edit")
      support.truthy(contains(accepted_preview, "搜索诊断（接受时的 Agent 草稿摘要，只读）"),
        "preview diagnostics section title")
      support.truthy(contains(accepted_preview, "搜索请求（执行器调用）：1 次"), "preview shows search calls")
      support.truthy(contains(accepted_preview, "采用数：1"), "preview stats remain Agent draft stats")
      support.truthy(contains(accepted_preview, "统计对应 Agent 草稿；用户之后的编辑不重算"),
        "preview states stats do not recalculate after user edit")

      local old_preview = captured.opts.preview({ old_line })
      support.truthy(contains(old_preview, "搜索请求（执行器调用）：1 次"), "legacy preview shows attempts")
      support.truthy(contains(old_preview, "核验数 / 采用数 / 复核 / 授权：未知"), "legacy preview adoption unknown")
      support.truthy(not contains(old_preview, "已采用"), "legacy preview never claims adoption")

      local no_meta_preview = captured.opts.preview({ no_meta_line })
      support.truthy(contains(no_meta_preview, "诊断：未知"), "no-metadata preview shows unknown")
      support.truthy(not contains(no_meta_preview, "已采用 1") and not contains(no_meta_preview, "采用数："), "no-metadata preview never claims adoption")
      support.truthy(contains(no_meta_preview, "不得据此推断"), "no-metadata preview shows non-inference disclaimer")
      local other_preview = captured.opts.preview({ other_line })
      support.truthy(contains(other_preview, "Provider: deepseek"), "other provider preview labels provider")
      support.truthy(contains(other_preview, "诊断：未知"), "other provider preview stays unknown")
      support.truthy(not contains(other_preview, "已采用 1") and not contains(other_preview, "采用数："), "other provider preview never claims adoption")
      support.truthy(contains(other_preview, "不得据此推断"), "other provider preview shows non-inference disclaimer")

      -- Clipboard and insert actions exclude diagnostics.
      vim.fn.setreg("+", "")
      captured.opts.actions["ctrl-y"]({ accepted_line })
      support.eq(vim.fn.getreg("+"), user_edited, "history copy copies body only")
      support.truthy(not contains(vim.fn.getreg("+"), "搜索诊断"), "history clipboard excludes diagnostics")

      vim.cmd("enew")
      local insert_buf = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(insert_buf, 0, -1, false, { "" })
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      captured.opts.actions["default"]({ accepted_line })
      local inserted = table.concat(vim.api.nvim_buf_get_lines(insert_buf, 0, -1, false), "\n")
      support.eq(inserted, user_edited, "history insert inserts body only")
      support.truthy(not contains(inserted, "搜索诊断"), "history insert excludes diagnostics")
    end, debug.traceback)
    package.loaded["fzf-lua"] = old_fzf
    package.loaded["s2t.ui.fzf.history"] = old_history_ui
    if not ui_ok then
      error(ui_err)
    end
  end, debug.traceback)

  compare_mod.open = saved_compare_open
  vim.o.columns = orig_columns
  vim.o.lines = orig_lines
  for _, item in ipairs(compares) do
    pcall(item.handle.close)
  end
  settle(40)
  agent._reset_for_test()
  if not ok then
    error(err)
  end
  print("OK polish diagnostics compare UI/history section")
end

local ok, err = xpcall(function()
  test_agent_progress_and_result_sanitize()
  test_queue_deadline_and_search_progress()
  test_protocol_fixtures_and_metadata()
  test_orchestrator_searching_status()
  test_compare_ui_and_history_accept()
end, debug.traceback)

agent._reset_for_test()
provider.set_default_provider(nil)
config_mod.get().ai.provider = nil
if not ok then
  error(err)
end
