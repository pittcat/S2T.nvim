local uv = vim.uv or vim.loop
local polish_diagnostics = require("s2t.core.polish_diagnostics")

local M = {}

local MAX_FRAME_BYTES = 256 * 1024
local CONTEXT_MAX_BYTES = 2048
local CONTEXT_MAX_ITEMS = 8
local VALID_KIND_ORDER = { "session", "document", "dictionary", "project" }
local VALID_KINDS = { session = true, document = true, dictionary = true, project = true }
local VALID_PROGRESS_STAGES = {
  received = true,
  validating = true,
  preparing = true,
  evidence = true,
  composing = true,
  searching = true,
  validating_result = true,
  done = true,
}

local active_tasks = {}
local queue = {}
local running_count = 0
local peak_running = 0
local peak_queued = 0
local latest_by_window = {}
local window_revisions = {}
local next_seq = 0
local all_handles = {}
local pumping = false
local autocmd_ready = false

local function close_handle(handle)
  if handle and not handle:is_closing() then
    pcall(handle.close, handle)
  end
end

local function agent_config()
  local cfg = require("s2t.config").get()
  return type(cfg.agent) == "table" and cfg.agent or {}
end

local function allowed_kinds_from_cfg(agent_cfg)
  local out = {}
  local kinds = type(agent_cfg.context) == "table" and agent_cfg.context.kinds or nil
  if type(kinds) ~= "table" then
    return out
  end
  local wanted = {}
  for _, kind in ipairs(kinds) do
    if type(kind) == "string" and VALID_KINDS[kind] then
      wanted[kind] = true
    end
  end
  for _, kind in ipairs(VALID_KIND_ORDER) do
    if wanted[kind] then
      table.insert(out, kind)
    end
  end
  return out
end

local function kind_allowed(task, kind)
  for _, allowed in ipairs(task.allowed_kinds or {}) do
    if allowed == kind then
      return true
    end
  end
  return false
end

local function matches_task(task, m)
  return type(task) == "table" and type(m) == "table"
    and m.request_id == task.request_id
    and m.revision == task.revision
    and m.target_id == task.target_id
end

M._matches_task = matches_task

local function remove_from_queue(task)
  for i, item in ipairs(queue) do
    if item.id == task.id then
      table.remove(queue, i)
      return
    end
  end
end

local function cleanup_task_io(task, kill_signal)
  if task.timer then
    local timer = task.timer
    task.timer = nil
    pcall(timer.stop, timer)
    close_handle(timer)
  end
  if kill_signal and task.handle and not task.handle:is_closing() then
    pcall(task.handle.kill, task.handle, kill_signal)
  end
  for _, key in ipairs({ "stdin_pipe", "stdout_pipe", "stderr_pipe" }) do
    local pipe = task[key]
    task[key] = nil
    if pipe then
      pcall(pipe.read_stop, pipe)
      close_handle(pipe)
    end
  end
end

local function release_task(task)
  if task.slot_held then
    task.slot_held = false
    running_count = math.max(0, running_count - 1)
  end
  active_tasks[task.id] = nil
  remove_from_queue(task)
  if task.window_key and latest_by_window[task.window_key] == task then
    latest_by_window[task.window_key] = nil
  end
end

local pump_queue

local function finish_failure(task, code, opts)
  if task.done or task.superseded then
    return
  end
  task.done = true
  cleanup_task_io(task, (opts and opts.kill_signal) or "sigkill")
  release_task(task)
  if opts and opts.silent then
    return
  end
  local on_error = task.options.on_error
  if type(on_error) == "function" then
    vim.schedule(function()
      local ok, err = pcall(on_error, code or "agent_error")
      if not ok then
        require("s2t.util.log").error("Agent", "on_error callback failed", { error = tostring(err) })
      end
    end)
  end
  pump_queue()
end

local function finish_success(task, result_msg)
  if task.done or task.superseded then
    return
  end
  task.done = true
  cleanup_task_io(task, nil)
  release_task(task)
  if task.handle then
    local lingering = task.handle
    vim.defer_fn(function()
      if lingering and not lingering:is_closing() then
        all_handles[task.id] = nil
        pcall(lingering.kill, lingering, "sigkill")
        close_handle(lingering)
      end
    end, 500)
  end
  local on_success = task.options.on_success
  if type(on_success) == "function" then
    local cfg = agent_config()
    local result = {
      original_text = task.text,
      preprocessed_text = task.text,
      output_text = result_msg.text,
      model = type(result_msg.model) == "string" and result_msg.model ~= "" and result_msg.model
        or task.model or cfg.model or "deepseek-flash",
      task = task.options.task or "vibe coding",
      timestamp = os.time(),
      tool_counts = polish_diagnostics.sanitize_tool_counts(result_msg.tool_counts),
    }
    local degrade_codes = polish_diagnostics.sanitize_degrade_codes(result_msg.degrade_codes)
    if degrade_codes ~= nil then
      result.degrade_codes = degrade_codes
    end
    local usage = polish_diagnostics.sanitize_usage(result_msg.usage)
    if usage ~= nil then
      result.usage = usage
    end
    local diagnostics = polish_diagnostics.sanitize_diagnostics(result_msg.diagnostics)
    if diagnostics ~= nil then
      result.diagnostics = diagnostics
    end
    if type(result_msg.prompt_version) == "string" and result_msg.prompt_version ~= ""
      and #result_msg.prompt_version <= 64 then
      result.prompt_version = result_msg.prompt_version
    end
    local ok, err = pcall(on_success, result)
    if not ok then
      require("s2t.util.log").error("Agent", "on_success callback failed", { error = tostring(err) })
    end
  end
  pump_queue()
end

local function contains_query(query_lower, fields)
  if query_lower == "" then
    return true
  end
  for _, field in ipairs(fields) do
    if type(field) == "string" and field:lower():find(query_lower, 1, true) then
      return true
    end
  end
  return false
end

local function valid_item_text(value)
  return type(value) == "string" and value ~= "" and #value <= 160
end

local function build_context_response(task, m)
  local base = {
    v = 1,
    type = "context_response",
    request_id = m.request_id,
    call_id = m.call_id,
    revision = m.revision,
    target_id = m.target_id,
  }
  local kind = m.kind
  if not kind_allowed(task, kind) then
    base.ok = false
    base.reason = "denied"
    return base
  end

  local ok_ctx, context_mod = pcall(require, "s2t.memory.context")
  if not ok_ctx then
    base.ok = false
    base.reason = "unavailable"
    return base
  end

  local raw_items = {}
  if kind == "session" then
    local ok_terms, terms = pcall(context_mod.session_terms)
    if ok_terms and type(terms) == "table" then
      for _, term in ipairs(terms) do
        if type(term) == "table" and valid_item_text(term.source) and valid_item_text(term.target) then
          table.insert(raw_items, {
            source = "session",
            matched_text = term.source,
            candidate = term.target,
            scope = "session",
            export_model = task.model_context_grant == true,
          })
        end
      end
    end
  elseif kind == "document" then
    local bufnr = task.bufnr
    if bufnr and type(bufnr) == "number" and vim.api.nvim_buf_is_valid(bufnr) then
      local ok_terms, terms = pcall(context_mod.document_terms, bufnr)
      if ok_terms and type(terms) == "table" then
        for _, term in ipairs(terms) do
          if type(term) == "table" and valid_item_text(term.target) then
            local matched = (type(term.alias) == "string" and term.alias ~= "") and term.alias or term.target
            if valid_item_text(matched) then
              table.insert(raw_items, {
                source = "document",
                matched_text = matched,
                candidate = term.target,
                scope = "document",
                export_model = task.model_context_grant == true,
              })
            end
          end
        end
      end
    end
  else
    base.ok = false
    base.reason = "unavailable"
    return base
  end

  local query_lower = type(m.query) == "string" and m.query:lower() or ""
  local limit = math.floor(tonumber(m.limit) or 5)
  if limit < 1 then
    limit = 1
  elseif limit > CONTEXT_MAX_ITEMS then
    limit = CONTEXT_MAX_ITEMS
  end
  local max_bytes = math.floor(tonumber(m.max_bytes) or CONTEXT_MAX_BYTES)
  if max_bytes < 128 then
    max_bytes = 128
  elseif max_bytes > CONTEXT_MAX_BYTES then
    max_bytes = CONTEXT_MAX_BYTES
  end

  local items = {}
  for _, candidate in ipairs(raw_items) do
    if #items >= limit then
      break
    end
    if contains_query(query_lower, { candidate.matched_text, candidate.candidate }) then
      table.insert(items, candidate)
      local probe = vim.tbl_extend("force", {}, base, { ok = true, items = items })
      if #vim.json.encode(probe) > max_bytes then
        table.remove(items)
        break
      end
    end
  end

  base.ok = true
  if #items > 0 then
    base.items = items
  end
  return base
end

M._build_context_response = build_context_response

local function write_stdin(task, msg)
  local pipe = task.stdin_pipe
  if not pipe or pipe:is_closing() or task.done then
    return false
  end
  local ok_encode, encoded = pcall(vim.json.encode, msg)
  if not ok_encode then
    return false
  end
  local ok_write = pcall(pipe.write, pipe, encoded .. "\n")
  return ok_write == true
end

local function progress_matches_task(task, m)
  if type(m.request_id) ~= "string" or m.request_id == "" or m.request_id ~= task.request_id then
    return false
  end
  if active_tasks[task.id] ~= task or task.status ~= "running" then
    return false
  end
  -- Legacy progress carries only request_id; it is accepted only for this active
  -- task and this child process. Optional identity fields must match when present.
  if m.revision ~= nil and m.revision ~= task.revision then
    return false
  end
  if m.target_id ~= nil and m.target_id ~= task.target_id then
    return false
  end
  return true
end

local function handle_progress(task, m)
  if not progress_matches_task(task, m) then
    return
  end
  if type(m.stage) ~= "string" or not VALID_PROGRESS_STAGES[m.stage] then
    return
  end
  local on_progress = task.options.on_progress
  if type(on_progress) ~= "function" then
    return
  end
  local info = { stage = m.stage }
  if m.revision ~= nil then
    info.revision = task.revision
  end
  if m.target_id ~= nil then
    info.target_id = task.target_id
  end
  local ok, err = pcall(on_progress, info)
  if not ok then
    require("s2t.util.log").error("Agent", "on_progress callback failed", { error = tostring(err) })
  end
end

local function handle_message(task, m)
  if task.done or task.superseded or type(m) ~= "table" or m.v ~= 1 then
    return
  end
  local mtype = m.type
  if mtype == "progress" then
    handle_progress(task, m)
    return
  end
  if mtype == "context_request" then
    if not matches_task(task, m) then
      return
    end
    if type(m.call_id) ~= "string" or m.call_id == "" or #m.call_id > 128 then
      return
    end
    local response = build_context_response(task, m)
    write_stdin(task, response)
    return
  end
  if mtype == "result" then
    if not matches_task(task, m) or type(m.text) ~= "string" then
      return
    end
    finish_success(task, m)
    return
  end
  if mtype == "error" then
    if m.request_id ~= task.request_id and m.request_id ~= "unknown" then
      return
    end
    finish_failure(task, type(m.code) == "string" and m.code or "agent_error")
    return
  end
  if mtype == "cancelled" then
    if matches_task(task, m) or m.request_id == task.request_id then
      finish_failure(task, "cancelled")
    end
  end
end

local function build_env(agent_cfg, model, ds_key)
  local env = {}
  local function push(key, value)
    if type(value) == "string" and value ~= "" then
      table.insert(env, key .. "=" .. value)
    end
  end
  local path = vim.env.PATH
  if not path or path == "" then
    path = "/usr/local/bin:/usr/bin:/bin"
  end
  push("PATH", path)
  push("HOME", vim.env.HOME)
  push("TMPDIR", vim.env.TMPDIR)
  push("LANG", vim.env.LANG or "en_US.UTF-8")
  if type(ds_key) == "string" and ds_key ~= "" then
    push("DEEPSEEK_API_KEY", ds_key)
  end
  if model then
    push("S2T_AGENT_MODEL", model)
  end
  if type(agent_cfg.base_url) == "string" and agent_cfg.base_url ~= "" then
    push("S2T_AGENT_BASE_URL", agent_cfg.base_url)
    local gk = agent_cfg.gateway_api_key
    if type(gk) ~= "string" or gk == "" then
      gk = ds_key
    end
    push("S2T_GATEWAY_API_KEY", gk)
  end
  return env
end

local function sanitize_snapshot(snapshot, text)
  if type(snapshot) ~= "table" then
    return nil
  end
  local mode = snapshot.mode
  if mode ~= "observe" and mode ~= "active" then
    return nil
  end
  local out = { mode = mode }
  if type(snapshot.project_id) == "string" and snapshot.project_id ~= "" and #snapshot.project_id <= 128 then
    out.project_id = snapshot.project_id
  end
  local document_terms = {}
  if type(snapshot.document_terms) == "table" then
    for _, item in ipairs(snapshot.document_terms) do
      if #document_terms >= 32 then
        break
      end
      if type(item) == "table" and valid_item_text(item.target) then
        local copy = { target = item.target }
        if item.alias ~= nil and valid_item_text(item.alias) then
          copy.alias = item.alias
        end
        table.insert(document_terms, copy)
      end
    end
  end
  if #document_terms > 0 then
    out.document_terms = document_terms
  end
  local session_terms = {}
  if type(snapshot.session_terms) == "table" then
    for _, item in ipairs(snapshot.session_terms) do
      if #session_terms >= 64 then
        break
      end
      if type(item) == "table" and valid_item_text(item.source) and valid_item_text(item.target)
        and type(item.age_seconds) == "number" and item.age_seconds >= 0 then
        table.insert(session_terms, {
          source = item.source,
          target = item.target,
          age_seconds = item.age_seconds,
        })
      end
    end
  end
  if #session_terms > 0 then
    out.session_terms = session_terms
  end
  local applied = {}
  if type(snapshot.applied) == "table" then
    for _, item in ipairs(snapshot.applied) do
      if #applied >= 200 then
        break
      end
      if type(item) == "table" and type(item.from) == "string" and type(item.to) == "string"
        and type(item.display_bytes) == "table"
        and type(item.display_bytes[1]) == "number" and type(item.display_bytes[2]) == "number" then
        local s, e = item.display_bytes[1], item.display_bytes[2]
        if s >= 0 and e > s and e <= #text and text:sub(s + 1, e) == item.to then
          local copy = {
            from = item.from,
            to = item.to,
            display_bytes = { s, e },
            export_model = false,
          }
          if type(item.source_bytes) == "table"
            and type(item.source_bytes[1]) == "number" and type(item.source_bytes[2]) == "number" then
            copy.source_bytes = { item.source_bytes[1], item.source_bytes[2] }
          end
          table.insert(applied, copy)
        end
      end
    end
  end
  local suggestions = {}
  if type(snapshot.suggestions) == "table" then
    for _, item in ipairs(snapshot.suggestions) do
      if #suggestions >= 200 then
        break
      end
      if type(item) == "table" and type(item.source) == "string" and type(item.target) == "string"
        and type(item.start) == "number" and type(item["end"]) == "number" then
        local s, e = item.start, item["end"]
        if s >= 0 and e > s and e <= #text and text:sub(s + 1, e) == item.source then
          local copy = {
            source = item.source,
            target = item.target,
            start = s,
            ["end"] = e,
            export_model = false,
          }
          if type(item.origin_kind) == "string" then
            copy.origin_kind = item.origin_kind
          end
          table.insert(suggestions, copy)
        end
      end
    end
  end
  if #applied > 0 then
    out.applied = applied
  end
  if #suggestions > 0 then
    out.suggestions = suggestions
  end
  return out
end

local function build_start_message(task)
  local agent_cfg = agent_config()
  local timeout_remaining = math.max(50, math.floor(task.deadline_at - uv.now()))
  if timeout_remaining > 120000 then
    timeout_remaining = 120000
  end
  local start_msg = {
    v = 1,
    type = "start",
    request_id = task.request_id,
    revision = task.revision,
    target_id = task.target_id,
    entry = task.entry,
    text = task.text,
    timeout_ms = timeout_remaining,
    grants = {
      model_context = task.model_context_grant == true,
      memory_terms_model = task.memory_terms_grant == true,
      search = task.search_grant == true,
    },
  }
  if task.model then
    start_msg.model = task.model
  end
  if #task.allowed_kinds > 0 then
    start_msg.capabilities = { context = vim.deepcopy(task.allowed_kinds) }
    start_msg.grants.allowed_context_kinds = vim.deepcopy(task.allowed_kinds)
  end
  local snapshot = task.memory_snapshot
  if type(snapshot) == "table" and (kind_allowed(task, "document") or kind_allowed(task, "session")) then
    snapshot = vim.deepcopy(snapshot)
    local ok_ctx, context_mod = pcall(require, "s2t.memory.context")
    if ok_ctx then
      if kind_allowed(task, "document") and task.bufnr and vim.api.nvim_buf_is_valid(task.bufnr) then
        local ok_terms, terms = pcall(context_mod.document_terms, task.bufnr)
        if ok_terms then
          snapshot.document_terms = terms
        end
      end
      if kind_allowed(task, "session") then
        local ok_terms, terms = pcall(context_mod.session_terms)
        if ok_terms then
          snapshot.session_terms = terms
        end
      end
    end
  end
  local memory = sanitize_snapshot(snapshot, task.text)
  if memory then
    start_msg.memory = memory
  end
  return start_msg, agent_cfg
end

local function start_task(task)
  if task.done or task.superseded then
    return
  end
  local agent_cfg = agent_config()
  local bin = type(agent_cfg.bin) == "string" and agent_cfg.bin ~= "" and agent_cfg.bin or "s2t-agent"
  local cmd, args
  if bin:match("%.ts$") then
    cmd = type(agent_cfg.bun_bin) == "string" and agent_cfg.bun_bin ~= "" and agent_cfg.bun_bin or "bun"
    args = { "--no-env-file", bin, "run" }
  elseif bin:match("%.js$") then
    cmd = type(agent_cfg.bun_bin) == "string" and agent_cfg.bun_bin ~= "" and agent_cfg.bun_bin or "bun"
    args = { bin, "run" }
  else
    cmd = bin
    args = { "run" }
  end

  local stdin_pipe = uv.new_pipe(false)
  local stdout_pipe = uv.new_pipe(false)
  local stderr_pipe = uv.new_pipe(false)
  task.stdin_pipe = stdin_pipe
  task.stdout_pipe = stdout_pipe
  task.stderr_pipe = stderr_pipe

  local cfg = require("s2t.config").get()
  local ds_key = cfg.deepseek and cfg.deepseek.api_key or nil
  local env = build_env(agent_cfg, task.model, ds_key)
  local start_msg = build_start_message(task)

  local handle = uv.spawn(cmd, {
    args = args,
    cwd = task.options.agent_cwd,
    env = env,
    stdio = { stdin_pipe, stdout_pipe, stderr_pipe },
  }, function(_code, _signal)
    all_handles[task.id] = nil
    close_handle(handle)
    vim.schedule(function()
      vim.defer_fn(function()
        if not task.done and not task.superseded then
          finish_failure(task, "agent_process_exit")
        end
      end, 20)
    end)
  end)

  if not handle then
    close_handle(stdin_pipe)
    close_handle(stdout_pipe)
    close_handle(stderr_pipe)
    task.stdin_pipe = nil
    task.stdout_pipe = nil
    task.stderr_pipe = nil
    task.handle = nil
    finish_failure(task, "agent_spawn_failed")
    return
  end

  task.handle = handle
  all_handles[task.id] = handle
  task.status = "running"
  task.slot_held = true
  running_count = running_count + 1
  if running_count > peak_running then
    peak_running = running_count
  end

  if task.timer then
    local old_timer = task.timer
    pcall(old_timer.stop, old_timer)
    close_handle(old_timer)
    task.timer = nil
  end
  local timer = uv.new_timer()
  task.timer = timer
  local delay = math.max(1, math.floor(task.deadline_at - uv.now()))
  timer:start(delay, 0, function()
    vim.schedule(function()
      if not task.done and not task.superseded then
        finish_failure(task, "agent_timeout")
      end
    end)
  end)

  stdout_pipe:read_start(function(err, chunk)
    if err or not chunk then
      return
    end
    vim.schedule(function()
      if task.done or task.superseded then
        return
      end
      task.buf = task.buf .. chunk
      while true do
        local nl = task.buf:find("\n", 1, true)
        if not nl then
          break
        end
        local line = task.buf:sub(1, nl - 1)
        task.buf = task.buf:sub(nl + 1)
        if line:sub(-1) == "\r" then
          line = line:sub(1, -2)
        end
        if #line > MAX_FRAME_BYTES then
          finish_failure(task, "frame_too_large")
          return
        end
        if line ~= "" then
          local ok_decode, decoded = pcall(vim.json.decode, line)
          if ok_decode and type(decoded) == "table" then
            handle_message(task, decoded)
            if task.done then
              return
            end
          end
        end
      end
      if #task.buf > MAX_FRAME_BYTES then
        finish_failure(task, "frame_too_large")
      end
    end)
  end)

  stderr_pipe:read_start(function(_err, _chunk)
  end)

  write_stdin(task, start_msg)
end

pump_queue = function()
  if pumping then
    return
  end
  pumping = true
  while true do
    local agent_cfg = agent_config()
    local max_parallel = tonumber(agent_cfg.max_parallel) or 2
    max_parallel = math.max(1, math.floor(max_parallel))
    if running_count >= max_parallel or #queue == 0 then
      break
    end
    local next_task = table.remove(queue, 1)
    if not next_task.done and not next_task.superseded then
      start_task(next_task)
    end
  end
  pumping = false
end

local function ensure_autocmd()
  if autocmd_ready then
    return
  end
  autocmd_ready = true
  local group = vim.api.nvim_create_augroup("S2TAgentProcesses", { clear = true })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      M.shutdown()
    end,
  })
end

function M.process_text(text, options)
  options = options or {}
  text = type(text) == "string" and text or ""
  ensure_autocmd()

  local agent_cfg = agent_config()
  local ctx_cfg = type(agent_cfg.context) == "table" and agent_cfg.context or {}
  local timeout_ms = tonumber(agent_cfg.timeout_ms) or 10000
  timeout_ms = math.floor(math.max(50, math.min(120000, timeout_ms)))

  local window_key = options.agent_window_key
  if window_key == nil then
    window_key = "default-window"
  end
  window_key = tostring(window_key)

  local prev = latest_by_window[window_key]
  if prev and not prev.done then
    prev.superseded = true
    cleanup_task_io(prev, "sigkill")
    release_task(prev)
  end
  if prev then
    prev.done = true
  end

  next_seq = next_seq + 1
  local request_id = string.format("s2t-%d-%d", uv.os_getpid(), next_seq)
  local revision = (window_revisions[window_key] or 0) + 1
  window_revisions[window_key] = revision

  local target_id = options.agent_target_id
  if type(target_id) ~= "string" or target_id == "" then
    target_id = vim.fn.sha256("window:" .. window_key):sub(1, 16)
  else
    target_id = target_id:sub(1, 128)
  end

  local model = nil
  if type(agent_cfg.model) == "string" and vim.trim(agent_cfg.model) ~= "" then
    model = vim.trim(agent_cfg.model)
  end

  local task = {
    id = request_id,
    request_id = request_id,
    revision = revision,
    target_id = target_id,
    window_key = window_key,
    entry = type(options.agent_entry) == "string" and options.agent_entry or "confirm_local",
    text = text,
    buf = "",
    model = model,
    memory_snapshot = options.agent_memory,
    allowed_kinds = allowed_kinds_from_cfg(agent_cfg),
    model_context_grant = ctx_cfg.model_context == true,
    memory_terms_grant = ctx_cfg.memory_terms_model == true,
    search_grant = agent_cfg.search == true,
    bufnr = options.agent_bufnr,
    deadline_at = uv.now() + timeout_ms,
    timeout_ms = timeout_ms,
    done = false,
    superseded = false,
    slot_held = false,
    options = options,
  }

  local max_parallel = math.max(1, math.floor(tonumber(agent_cfg.max_parallel) or 2))
  local queue_limit = math.max(0, math.floor(tonumber(agent_cfg.queue_limit) or 4))
  active_tasks[task.id] = task
  latest_by_window[window_key] = task

  local handle_obj = {
    request_id = request_id,
    cancel = function(signal)
      if task.done or task.superseded then
        return
      end
      if task.status == "running" then
        write_stdin(task, { v = 1, type = "cancel", request_id = task.request_id, revision = task.revision })
        cleanup_task_io(task, signal == "sigkill" and "sigkill" or "sigterm")
      else
        cleanup_task_io(task, nil)
      end
      task.done = true
      release_task(task)
      local on_error = options.on_error
      if type(on_error) == "function" then
        vim.schedule(function()
          local ok, err = pcall(on_error, "cancelled")
          if not ok then
            require("s2t.util.log").error("Agent", "on_error callback failed", { error = tostring(err) })
          end
        end)
      end
      pump_queue()
    end,
  }

  if running_count < max_parallel then
    start_task(task)
  elseif #queue < queue_limit then
    task.status = "queued"
    table.insert(queue, task)
    if #queue > peak_queued then
      peak_queued = #queue
    end
    local timer = uv.new_timer()
    task.timer = timer
    timer:start(timeout_ms, 0, function()
      vim.schedule(function()
        if not task.done and not task.superseded and task.status == "queued" then
          finish_failure(task, "agent_timeout")
        end
      end)
    end)
  else
    task.done = true
    release_task(task)
    vim.schedule(function()
      require("s2t.ui.notify").warn("s2t-agent busy, kept original text")
      if type(options.on_error) == "function" then
        pcall(options.on_error, "agent_busy")
      end
    end)
  end

  return handle_obj
end

function M._pool_stats()
  local active_count = 0
  for _ in pairs(active_tasks) do
    active_count = active_count + 1
  end
  local handle_count = 0
  for _ in pairs(all_handles) do
    handle_count = handle_count + 1
  end
  return {
    running = running_count,
    queued = #queue,
    active = active_count,
    peak_running = peak_running,
    peak_queued = peak_queued,
    open_handles = handle_count,
  }
end

function M._reset_for_test()
  local ids = {}
  for id, _ in pairs(active_tasks) do
    table.insert(ids, id)
  end
  for _, id in ipairs(ids) do
    local task = active_tasks[id]
    if task then
      task.superseded = true
      task.done = true
      cleanup_task_io(task, "sigkill")
    end
  end
  for id, handle in pairs(all_handles) do
    if handle and not handle:is_closing() then
      pcall(handle.kill, handle, "sigkill")
      close_handle(handle)
    end
    all_handles[id] = nil
  end
  active_tasks = {}
  queue = {}
  latest_by_window = {}
  window_revisions = {}
  running_count = 0
  peak_running = 0
  peak_queued = 0
  pumping = false
end

function M.shutdown()
  for _, task in pairs(active_tasks) do
    task.superseded = true
    task.done = true
    cleanup_task_io(task, "sigkill")
    if task.handle and not task.handle:is_closing() then
      pcall(task.handle.kill, task.handle, "sigkill")
      close_handle(task.handle)
    end
  end
  active_tasks = {}
  queue = {}
  running_count = 0
  for id, handle in pairs(all_handles) do
    if handle and not handle:is_closing() then
      pcall(handle.kill, handle, "sigkill")
      close_handle(handle)
    end
    all_handles[id] = nil
  end
end

return M
