local log = require("s2t.util.log")

local uv = vim.uv or vim.loop

local M = {}

M.PROTOCOL_VERSION = 1
M.SCHEMA_VERSION = 3

local function expand_path(path)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  if path:sub(1, 1) == "~" then
    return vim.fn.expand(path)
  end
  return path
end

local function cli_mode_option(cfg)
  if type(cfg) == "table" then
    local mode = cfg.cli_mode
    if mode == "off" or mode == "suggest" or mode == "protect" then
      return mode
    end
  end
  return "suggest"
end

local function enhance_option(cfg)
  if type(cfg) ~= "table" then
    return nil
  end
  local raw = cfg.enhance
  if type(raw) ~= "string" then
    return nil
  end
  local trimmed = raw:match("^%s*(.-)%s*$")
  if trimmed == "" then
    return nil
  end
  local parts = {}
  for part in (trimmed .. ","):gmatch("([^,]*),") do
    local token = part:match("^%s*(.-)%s*$")
    if token == "" then
      return nil
    end
    table.insert(parts, token)
  end
  return table.concat(parts, ",")
end

local function command_prefix(cfg, args)
  local bin = type(cfg) == "table" and cfg.bin or nil
  if type(bin) ~= "string" or bin == "" then
    bin = "s2t-memory"
  end
  local command = { bin }
  local data_dir = expand_path(type(cfg) == "table" and cfg.data_dir or nil)
  if data_dir then
    table.insert(command, "--data-dir")
    table.insert(command, data_dir)
  end
  local resources_dir = expand_path(type(cfg) == "table" and cfg.resources_dir or nil)
  if resources_dir and resources_dir ~= "" then
    table.insert(command, "--resources-dir")
    table.insert(command, resources_dir)
  end
  for _, arg in ipairs(args or {}) do
    table.insert(command, tostring(arg))
  end
  return command
end

local function decode_json(text)
  if type(text) ~= "string" then
    return nil
  end
  local trimmed = vim.trim(text)
  if trimmed == "" then
    return nil
  end
  local ok, decoded = pcall(vim.json.decode, trimmed)
  if not ok or type(decoded) ~= "table" then
    return nil
  end
  return decoded
end

local function error_from_output(out)
  local parsed = decode_json(out and out.stdout)
  if parsed and type(parsed.error) == "table" and type(parsed.error.code) == "string" then
    return { code = parsed.error.code }
  end
  if out and out.code == 127 then
    return { code = "cli_unavailable" }
  end
  return { code = "cli_failed" }
end

local function null_value(value)
  return value == nil or value == vim.NIL
end

local function valid_range(value)
  return type(value) == "table"
    and type(value[1]) == "number"
    and type(value[2]) == "number"
    and value[1] >= 0
    and value[1] <= value[2]
end

local function valid_applied_ref(ref, text, raw_text)
  if type(ref) ~= "table" then
    return false
  end
  if type(ref.occurrence_id) ~= "string" or ref.occurrence_id == "" then
    return false
  end
  if type(ref.rule_id) ~= "string" or ref.rule_id == "" then
    return false
  end
  if type(ref.revision) ~= "number" or ref.revision < 1 then
    return false
  end
  if type(ref.from) ~= "string" or type(ref.to) ~= "string" then
    return false
  end
  if not valid_range(ref.source_bytes) or not valid_range(ref.display_bytes) then
    return false
  end
  local source_start, source_end = ref.source_bytes[1], ref.source_bytes[2]
  if source_end > #raw_text or raw_text:sub(source_start + 1, source_end) ~= ref.from then
    return false
  end
  local display_start, display_end = ref.display_bytes[1], ref.display_bytes[2]
  if display_end > #text or text:sub(display_start + 1, display_end) ~= ref.to then
    return false
  end
  return true
end

local function valid_mode_value(value)
  return value == "off" or value == "suggest" or value == "protect"
end

local function valid_enhancement_value(value)
  return value == "off" or value == "available" or value == "unavailable"
end

local function validate_suggestion(item, text)
  if type(item) ~= "table" then
    return false
  end
  local start_pos, end_pos = item.start, item["end"]
  if type(start_pos) ~= "number" or type(end_pos) ~= "number"
    or start_pos < 0 or end_pos < start_pos or end_pos > #text
    or start_pos ~= math.floor(start_pos) or end_pos ~= math.floor(end_pos) then
    return false
  end
  if type(item.source) ~= "string" or text:sub(start_pos + 1, end_pos) ~= item.source then
    return false
  end
  for _, key in ipairs({ "target", "matched_form", "matched_kind", "support" }) do
    if type(item[key]) ~= "string" or item[key] == "" then
      return false
    end
  end
  if type(item.score) ~= "number" then
    return false
  end
  if type(item.reasons) ~= "table" then
    return false
  end
  for _, reason in ipairs(item.reasons) do
    if type(reason) ~= "string" then
      return false
    end
  end
  return true
end

local function validate_risk_item(item, text)
  if type(item) ~= "table" then
    return false
  end
  if type(item.rule_id) ~= "string" or item.rule_id == "" then
    return false
  end
  if type(item.revision) ~= "number" or item.revision < 1 then
    return false
  end
  if not valid_range(item.source_bytes) then
    return false
  end
  if item.source_bytes[2] > #text then
    return false
  end
  return type(item.reason) == "string" and item.reason ~= ""
end

local function validate_optional_correct_fields(parsed, request)
  if parsed.mode ~= nil and not valid_mode_value(parsed.mode) then
    return false
  end
  if parsed.enhancement ~= nil and not valid_enhancement_value(parsed.enhancement) then
    return false
  end
  if parsed.suggestions ~= nil then
    if type(parsed.suggestions) ~= "table" then
      return false
    end
    for _, suggestion in ipairs(parsed.suggestions) do
      if not validate_suggestion(suggestion, request.text) then
        return false
      end
    end
  end
  for _, key in ipairs({ "warnings", "interceptions" }) do
    local value = parsed[key]
    if value ~= nil then
      if type(value) ~= "table" then
        return false
      end
      for _, item in ipairs(value) do
        if not validate_risk_item(item, request.text) then
          return false
        end
      end
    end
  end
  return true
end

local function validate_correct(parsed, request)
  if type(parsed.text) ~= "string" then
    return false, { code = "invalid_response" }
  end
  if type(parsed.not_ready) ~= "boolean" then
    return false, { code = "invalid_response" }
  end
  if type(parsed.applied) ~= "table" then
    return false, { code = "invalid_response" }
  end
  if not validate_optional_correct_fields(parsed, request) then
    return false, { code = "invalid_response" }
  end
  if request.observe and parsed.text ~= request.text then
    return false, { code = "invalid_response" }
  end
  if parsed.not_ready then
    if not null_value(parsed.db_generation) or #parsed.applied > 0 then
      return false, { code = "invalid_response" }
    end
    return true
  end
  if type(parsed.db_generation) ~= "string" or parsed.db_generation == "" then
    return false, { code = "invalid_response" }
  end
  for _, ref in ipairs(parsed.applied) do
    if not valid_applied_ref(ref, parsed.text, request.text) then
      return false, { code = "invalid_response" }
    end
  end
  return true
end

local function validate_learn(parsed)
  for _, key in ipairs({ "duplicate", "stale_generation", "stale_event" }) do
    if type(parsed[key]) ~= "boolean" then
      return false, { code = "invalid_response" }
    end
  end
  if parsed.mode ~= nil and not valid_mode_value(parsed.mode) then
    return false, { code = "invalid_response" }
  end
  if parsed.enhancement ~= nil and not valid_enhancement_value(parsed.enhancement) then
    return false, { code = "invalid_response" }
  end
  if parsed.enhanced_candidates ~= nil then
    if type(parsed.enhanced_candidates) ~= "table" then
      return false, { code = "invalid_response" }
    end
    for _, candidate in ipairs(parsed.enhanced_candidates) do
      if type(candidate) ~= "table" then
        return false, { code = "invalid_response" }
      end
      for _, key in ipairs({ "source", "target", "reason" }) do
        if type(candidate[key]) ~= "string" or candidate[key] == "" then
          return false, { code = "invalid_response" }
        end
      end
      if type(candidate.occurrences) ~= "number"
        or candidate.occurrences < 1
        or candidate.occurrences ~= math.floor(candidate.occurrences) then
        return false, { code = "invalid_response" }
      end
    end
  end
  for _, key in ipairs({ "candidates", "paused" }) do
    if type(parsed[key]) ~= "number" or parsed[key] < 0 then
      return false, { code = "invalid_response" }
    end
  end
  -- Schema 2 responses omit conflicts/feedback; schema 3 adds them.
  if parsed.conflicts ~= nil and (type(parsed.conflicts) ~= "number" or parsed.conflicts < 0) then
    return false, { code = "invalid_response" }
  end
  if parsed.feedback ~= nil then
    if type(parsed.feedback) ~= "table" then
      return false, { code = "invalid_response" }
    end
    for _, key in ipairs({ "kept", "reverted", "competing", "unknown" }) do
      local value = parsed.feedback[key]
      if type(value) ~= "number" or value < 0 then
        return false, { code = "invalid_response" }
      end
    end
  end
  if type(parsed.skipped) ~= "table" then
    return false, { code = "invalid_response" }
  end
  return true
end

local function validate_init(parsed)
  if parsed.ok ~= true then
    return false, { code = "invalid_response" }
  end
  if parsed.protocol_version ~= M.PROTOCOL_VERSION then
    return false, { code = "version_mismatch" }
  end
  if type(parsed.schema_version) ~= "number" or parsed.schema_version < 1 then
    return false, { code = "invalid_response" }
  end
  if parsed.schema_version > M.SCHEMA_VERSION then
    return false, { code = "schema_too_new" }
  end
  if type(parsed.db_generation) ~= "string" or parsed.db_generation == "" then
    return false, { code = "invalid_response" }
  end
  return true
end

local function validate_memory(parsed)
  if parsed.ok ~= true then
    return false, { code = "invalid_response" }
  end
  return true
end

---Run one JSON protocol request without a shell.
---@param cfg table|nil memory config
---@param args string[] CLI arguments after the global --data-dir
---@param payload table|nil JSON request (nil sends no stdin)
---@param opts table|nil { timeout_ms, validate }
---@param cb function(ok:boolean, err:table|nil, response:table|nil)
function M.request(cfg, args, payload, opts, cb)
  opts = opts or {}
  local handle = { done = false }
  local done = false
  local proc = nil
  local timer = nil

  local function close_timer()
    if timer then
      local current = timer
      timer = nil
      pcall(function()
        if not current:is_closing() then
          current:stop()
          current:close()
        end
      end)
    end
  end

  local function finish(ok, err, response)
    if done then
      return
    end
    done = true
    handle.done = true
    close_timer()
    vim.schedule(function()
      if type(cb) == "function" then
        pcall(cb, ok, err, response)
      end
    end)
  end

  handle.cancel = function()
    if done then
      return
    end
    if proc and proc.kill then
      pcall(proc.kill, proc, 9)
    end
    finish(false, { code = "cancelled" })
  end

  if type(vim.system) ~= "function" then
    finish(false, { code = "cli_unavailable" })
    return handle
  end

  local command = command_prefix(cfg, args)
  local timeout = tonumber(opts.timeout_ms or (type(cfg) == "table" and cfg.timeout_ms) or 100)
  if not timeout or timeout <= 0 then
    timeout = 100
  end
  local stdin = payload ~= nil and vim.json.encode(payload) or nil

  local ok, obj = pcall(vim.system, command, {
    stdin = stdin,
    text = true,
  }, function(out)
    if done then
      return
    end
    local exit_code = out and out.code
    if exit_code ~= 0 then
      finish(false, error_from_output(out))
      return
    end
    local parsed = decode_json(out and out.stdout)
    if not parsed then
      finish(false, { code = "invalid_response" })
      return
    end
    if parsed.v ~= M.PROTOCOL_VERSION then
      finish(false, { code = "version_mismatch" })
      return
    end
    if opts.validate then
      local valid, err = opts.validate(parsed)
      if not valid then
        finish(false, err or { code = "invalid_response" })
        return
      end
    end
    finish(true, nil, parsed)
  end)

  if not ok then
    finish(false, { code = "cli_unavailable" })
    return handle
  end
  proc = obj
  if done then
    return handle
  end

  timer = uv.new_timer()
  timer:start(timeout, 0, function()
    vim.schedule(function()
      if done then
        return
      end
      if proc and proc.kill then
        pcall(proc.kill, proc, 9)
      end
      finish(false, { code = "timeout" })
    end)
  end)
  return handle
end

function M.init(cfg, cb)
  local timeout = type(cfg) == "table" and cfg.manage_timeout_ms or 5000
  return M.request(cfg, { "memory", "init" }, nil, {
    timeout_ms = timeout,
    validate = validate_init,
  }, function(ok, err, response)
    if not ok and err then
      log.warn("Memory", "init failed", { code = err.code or "unknown_error" })
    end
    if type(cb) == "function" then
      cb(ok, err, response)
    end
  end)
end

function M.correct(cfg, payload, cb)
  local request = {
    v = M.PROTOCOL_VERSION,
    mode = cli_mode_option(cfg),
    text = type(payload) == "table" and payload.text or "",
    observe = type(payload) == "table" and payload.observe == true,
  }
  local timeout = type(cfg) == "table" and cfg.timeout_ms or 100
  local args = { "correct" }
  local enhance = enhance_option(cfg)
  if enhance then
    table.insert(args, "--enhance")
    table.insert(args, enhance)
  end
  return M.request(cfg, args, request, {
    timeout_ms = timeout,
    validate = function(parsed)
      return validate_correct(parsed, request)
    end,
  }, cb)
end

function M.learn(cfg, payload, cb)
  local timeout = type(cfg) == "table" and cfg.learn_timeout_ms or 2000
  local request = payload
  if type(payload) == "table" then
    request = vim.deepcopy(payload)
    request.mode = cli_mode_option(cfg)
  end
  return M.request(cfg, { "learn" }, request, {
    timeout_ms = timeout,
    validate = validate_learn,
  }, cb)
end


local function validate_memory_action(action, parsed)
  local ok, err = validate_memory(parsed)
  if not ok then
    return false, err
  end
  if action == "approve-batch" and type(parsed.approved) ~= "table" then
    return false, { code = "invalid_response" }
  end
  if action == "export-hotwords" then
    if type(parsed.path) ~= "string" or type(parsed.terms) ~= "number" then
      return false, { code = "invalid_response" }
    end
  end
  if action == "policy" and type(parsed.policy) ~= "table" then
    return false, { code = "invalid_response" }
  end
  if action == "confirm" and type(parsed.rule) ~= "table" then
    return false, { code = "invalid_response" }
  end
  return true
end

function M.confirm(cfg, payload, cb)
  local timeout = type(cfg) == "table" and cfg.manage_timeout_ms or 5000
  return M.request(cfg, { "memory", "confirm" }, payload, {
    timeout_ms = timeout,
    validate = function(parsed)
      return validate_memory_action("confirm", parsed)
    end,
  }, cb)
end

---Run one `memory` management subcommand. `payload` is optional stdin JSON
---(used by approve-batch); pass `cb` as the third argument when no stdin is sent.
---@param cfg table|nil memory config
---@param argv string[] argv after `memory`
---@param payload table|function|nil JSON request or callback
---@param cb function|nil callback
function M.memory(cfg, argv, payload, cb)
  if type(payload) == "function" and cb == nil then
    cb = payload
    payload = nil
  end
  local args = { "memory" }
  for _, value in ipairs(argv or {}) do
    table.insert(args, tostring(value))
  end
  local action = type(argv) == "table" and tostring(argv[1] or "") or ""
  local timeout = type(cfg) == "table" and cfg.manage_timeout_ms or 5000
  return M.request(cfg, args, payload, {
    timeout_ms = timeout,
    validate = function(parsed)
      return validate_memory_action(action, parsed)
    end,
  }, cb)
end

---Run a top-level CLI command such as stats/evaluate/observations/explain.
---@param cfg table|nil memory config
---@param argv string[] complete CLI argv
---@param cb function callback
function M.command(cfg, argv, cb)
  local args = {}
  for _, value in ipairs(argv or {}) do
    table.insert(args, tostring(value))
  end
  local timeout = type(cfg) == "table" and cfg.manage_timeout_ms or 5000
  return M.request(cfg, args, nil, {
    timeout_ms = timeout,
    validate = validate_memory,
  }, cb)
end

return M
