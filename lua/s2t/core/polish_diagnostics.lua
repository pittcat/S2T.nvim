-- Sanitized semantic-polish diagnostics shared by the agent callback, compare UI and history UI.
-- This module never inspects or rewrites polished text; callers keep diagnostics separate from body.
local M = {}

local VALID_REVIEW = {
  not_run = true,
  passed = true,
  corrected = true,
  skipped = true,
  failed = true,
}

local VALID_FALLBACK = {
  none = true,
  output_rejected = true,
  model_failure = true,
  deadline_exceeded = true,
}

local VALID_REASONS = {
  search_not_authorized = true,
  search_not_triggered = true,
  candidate_rejected = true,
  search_budget_exhausted = true,
  search_timeout = true,
  search_unavailable = true,
  search_conflict = true,
  kept_by_model = true,
  output_rejected = true,
  model_unavailable = true,
  deadline_exceeded = true,
}

local VALID_DEGRADE = {
  memory_off = true,
  memory_unavailable = true,
  memory_timeout = true,
  memory_not_ready = true,
  memory_protocol_error = true,
  memory_stale_range = true,
  context_not_authorized = true,
  context_unavailable = true,
  context_timeout = true,
  context_denied = true,
  context_stale_revision = true,
  context_budget_exhausted = true,
  search_not_authorized = true,
  search_candidate_unknown = true,
  search_timeout = true,
  search_unavailable = true,
  search_conflict = true,
  search_budget_exhausted = true,
  review_unavailable = true,
  review_timeout = true,
  review_rejected = true,
  review_skipped = true,
  literal_restored_fallback = true,
  validation_fallback = true,
  model_timeout = true,
  model_auth_error = true,
  model_account_error = true,
  model_rate_limited = true,
  model_unavailable = true,
  output_rejected = true,
  deadline_exceeded = true,
  queue_busy = true,
  cancelled = true,
}

local REASON_LABELS = {
  search_not_authorized = "未授权",
  search_not_triggered = "未触发",
  candidate_rejected = "候选被拒",
  search_budget_exhausted = "搜索额度不足",
  search_timeout = "搜索超时",
  search_unavailable = "搜索不可用",
  search_conflict = "证据冲突",
  kept_by_model = "模型选择保留",
  output_rejected = "输出被拒",
  model_unavailable = "模型不可用",
  deadline_exceeded = "超过总时限",
}

local REVIEW_LABELS = {
  not_run = "未运行",
  passed = "通过",
  corrected = "已纠正",
  skipped = "跳过",
  failed = "失败",
}

local FALLBACK_LABELS = {
  none = "无",
  output_rejected = "输出被拒",
  model_failure = "模型失败",
  deadline_exceeded = "超过总时限",
}

local function nonneg_int(value)
  if type(value) == "number" and value >= 0 and value == math.floor(value) and value < 1e12 then
    return value
  end
  return nil
end

local function finite_nonneg(value)
  if type(value) == "number" and value >= 0 and value == value and value ~= math.huge and value < 1e12 then
    return value
  end
  return nil
end

local function sanitize_reason_list(raw)
  if type(raw) ~= "table" then
    return nil
  end
  local out = {}
  local seen = {}
  for _, item in ipairs(raw) do
    if type(item) == "string" and VALID_REASONS[item] and not seen[item] then
      seen[item] = true
      table.insert(out, item)
    end
  end
  return out
end

local function sanitize_code_list(raw)
  if type(raw) ~= "table" then
    return nil
  end
  local out = {}
  local seen = {}
  for _, item in ipairs(raw) do
    if type(item) == "string" and VALID_DEGRADE[item] and not seen[item] then
      seen[item] = true
      table.insert(out, item)
    end
  end
  return out
end

function M.sanitize_tool_counts(raw)
  if type(raw) ~= "table" then
    return nil
  end
  local out = {}
  local any = false
  for _, key in ipairs({ "model_requests", "context_requests", "search_requests", "rejected_tool_calls" }) do
    local value = nonneg_int(raw[key])
    if value ~= nil then
      out[key] = value
      any = true
    end
  end
  if not any then
    return nil
  end
  return out
end

function M.sanitize_usage(raw)
  if type(raw) ~= "table" then
    return nil
  end
  local input = nonneg_int(raw.input_tokens)
  local output = nonneg_int(raw.output_tokens)
  if input == nil or output == nil then
    return nil
  end
  return { input_tokens = input, output_tokens = output }
end

function M.sanitize_degrade_codes(raw)
  return sanitize_code_list(raw)
end

function M.sanitize_diagnostics(raw)
  if type(raw) ~= "table" then
    return nil
  end
  local out = {}
  local any = false
  if type(raw.search_authorized) == "boolean" then
    out.search_authorized = raw.search_authorized
    any = true
  end
  local candidates = nonneg_int(raw.candidates)
  if candidates ~= nil then
    out.candidates = candidates
    any = true
  end
  local verified = nonneg_int(raw.verified)
  if verified ~= nil then
    out.verified = verified
    any = true
  end
  local adopted = nonneg_int(raw.adopted)
  if adopted ~= nil then
    out.adopted = adopted
    any = true
  end
  local reasons = sanitize_reason_list(raw.blocked_reasons)
  if reasons ~= nil then
    out.blocked_reasons = reasons
    any = true
  end
  if type(raw.review_status) == "string" and VALID_REVIEW[raw.review_status] then
    out.review_status = raw.review_status
    any = true
  end
  if type(raw.fallback) == "string" and VALID_FALLBACK[raw.fallback] then
    out.fallback = raw.fallback
    any = true
  end
  local elapsed = finite_nonneg(raw.elapsed_ms)
  if elapsed ~= nil then
    out.elapsed_ms = elapsed
    any = true
  end
  if not any then
    return nil
  end
  return out
end

-- Extract only validated, finite, enumerated diagnostic facts from an agent result.
function M.from_result(result)
  if type(result) ~= "table" then
    return nil
  end
  local diag = M.sanitize_diagnostics(result.diagnostics)
  local counts = M.sanitize_tool_counts(result.tool_counts)
  local codes = sanitize_code_list(result.degrade_codes)
  local prompt_version = nil
  if type(result.prompt_version) == "string" and result.prompt_version ~= "" and #result.prompt_version <= 64 then
    prompt_version = result.prompt_version
  end
  if diag == nil and counts == nil and codes == nil and prompt_version == nil then
    return nil
  end
  local summary = {
    diagnosed = diag ~= nil,
    diagnostics = diag,
    tool_counts = counts,
    degrade_codes = codes,
  }
  if prompt_version ~= nil then
    summary.prompt_version = prompt_version
  end
  return summary
end

local function has_reason(diag, name)
  if not diag or type(diag.blocked_reasons) ~= "table" then
    return false
  end
  for _, reason in ipairs(diag.blocked_reasons) do
    if reason == name then
      return true
    end
  end
  return false
end

local function attempts_from(summary)
  if type(summary) ~= "table" or type(summary.tool_counts) ~= "table" then
    return nil
  end
  return nonneg_int(summary.tool_counts.search_requests)
end

-- Classify only from facts present in diagnostics; never infer adoption from final text.
function M.classify(summary)
  if type(summary) ~= "table" then
    return "unknown", "搜索诊断：未知（无诊断信息或旧版/其他 provider）"
  end
  local diag = summary.diagnostics
  local attempts = attempts_from(summary)
  if type(diag) ~= "table" then
    if attempts == nil then
      return "unknown", "搜索诊断：未知（诊断缺失）"
    elseif attempts > 0 then
      return "attempted_unknown", string.format("搜索：已尝试 %d 次；核验与采用情况未知", attempts)
    else
      return "attempted_unknown", "搜索尝试：0 次；未授权/未触发/采用情况未知"
    end
  end
  if diag.search_authorized == false then
    return "not_authorized", "搜索：未授权（关闭）"
  end
  if diag.search_authorized ~= true then
    return "unknown", "搜索：授权情况未知"
  end
  local output_rejected = diag.fallback == "output_rejected"
    or has_reason(diag, "output_rejected")
    or (type(diag.adopted) == "number" and diag.adopted == 0 and diag.review_status == "failed")
  if attempts == nil then
    if output_rejected then
      return "output_rejected", "输出被拒；采用数 0；搜索尝试次数未知"
    end
    return "unknown", "搜索：已授权；尝试情况未知"
  end
  if attempts == 0 then
    local blocked = has_reason(diag, "candidate_rejected")
      or has_reason(diag, "search_budget_exhausted")
      or has_reason(diag, "search_unavailable")
      or has_reason(diag, "search_timeout")
      or has_reason(diag, "search_conflict")
      or has_reason(diag, "deadline_exceeded")
      or has_reason(diag, "model_unavailable")
    if blocked then
      return "blocked", "搜索：调用受阻（未执行）"
    end
    if has_reason(diag, "search_not_triggered") or diag.candidates == 0 then
      return "not_triggered", "搜索：未触发（无需公开核验）"
    end
    if output_rejected then
      return "output_rejected", "输出被拒（未执行搜索；采用数 0）"
    end
    return "not_triggered", "搜索：未触发"
  end
  -- attempts > 0
  if output_rejected then
    return "output_rejected", "搜索：已尝试；输出被拒（采用数 0）"
  end
  if diag.verified == 0 then
    return "insufficient", "搜索：已尝试；证据不足/未核验"
  end
  if diag.adopted == nil then
    return "attempted_unknown", "搜索：已尝试；采用情况未知（旧版未提供逐次采纳）"
  end
  if diag.adopted > 0 then
    return "adopted", string.format("搜索：已尝试；已采用 %d 处", diag.adopted)
  end
  if type(diag.verified) == "number" and diag.verified > 0 then
    return "verified_not_adopted", "搜索：已尝试；已核验但未采用"
  end
  return "insufficient", "搜索：已尝试；证据不足"
end

local function format_reasons(reasons)
  if type(reasons) ~= "table" or #reasons == 0 then
    return "无"
  end
  local parts = {}
  for _, reason in ipairs(reasons) do
    local label = REASON_LABELS[reason] or reason
    table.insert(parts, label .. "(" .. reason .. ")")
  end
  return table.concat(parts, "，")
end

-- Render read-only diagnostic lines. Body text is never read, copied or modified here.
function M.lines(summary, opts)
  opts = opts or {}
  local out = {}
  table.insert(out, opts.title or "搜索诊断（对应 Agent 草稿，只读）")
  if type(summary) ~= "table" then
    table.insert(out, "诊断：未知（旧记录、其他 provider 或未提供诊断）")
    table.insert(out, "搜索授权 / 候选 / 核验 / 采用：未知")
    table.insert(out, "不得据此推断未核验、未搜索或已采用。")
    return out
  end
  local diag = summary.diagnostics
  local attempts = attempts_from(summary)
  local _, category = M.classify(summary)
  table.insert(out, "状态：" .. category)
  if attempts ~= nil then
    table.insert(out, string.format("搜索请求（执行器调用）：%d 次", attempts))
  else
    table.insert(out, "搜索请求（执行器调用）：未知")
  end
  if type(diag) ~= "table" then
    table.insert(out, "扩展诊断：缺失（旧版 Agent 或未提供）")
    table.insert(out, "核验数 / 采用数 / 复核 / 授权：未知")
  else
    if type(diag.search_authorized) == "boolean" then
      table.insert(out, "搜索授权：" .. (diag.search_authorized and "开启" or "关闭"))
    else
      table.insert(out, "搜索授权：未知")
    end
    table.insert(out, "候选数：" .. (type(diag.candidates) == "number" and tostring(diag.candidates) or "未知"))
    table.insert(out, "核验数：" .. (type(diag.verified) == "number" and tostring(diag.verified) or "未知"))
    if type(diag.adopted) == "number" then
      table.insert(out, "采用数：" .. tostring(diag.adopted))
    else
      table.insert(out, "采用数：未知（旧版无法判断逐次采纳）")
    end
    table.insert(out, "受阻/保留原因：" .. format_reasons(diag.blocked_reasons))
    if type(diag.review_status) == "string" then
      local rev = diag.review_status
      table.insert(out, "复核：" .. (REVIEW_LABELS[rev] or rev) .. "(" .. rev .. ")")
    else
      table.insert(out, "复核：未知")
    end
    if type(diag.fallback) == "string" then
      local fb = diag.fallback
      table.insert(out, "回退：" .. (FALLBACK_LABELS[fb] or fb) .. "(" .. fb .. ")")
    else
      table.insert(out, "回退：未知")
    end
    if type(diag.elapsed_ms) == "number" then
      table.insert(out, string.format("Agent 耗时：%d ms", math.floor(diag.elapsed_ms + 0.5)))
    else
      table.insert(out, "Agent 耗时：未知")
    end
  end
  if type(summary.degrade_codes) == "table" and #summary.degrade_codes > 0 then
    table.insert(out, "降级码：" .. table.concat(summary.degrade_codes, ", "))
  elseif type(summary.degrade_codes) == "table" then
    table.insert(out, "降级码：无")
  else
    table.insert(out, "降级码：未知")
  end
  if type(summary.prompt_version) == "string" then
    table.insert(out, "提示词版本：" .. summary.prompt_version)
  end
  table.insert(out, "说明：统计对应 Agent 草稿；用户之后的编辑不重算，正文与诊断分离。")
  return out
end

function M.short_summary(summary)
  if type(summary) ~= "table" then
    return nil
  end
  local kind, text = M.classify(summary)
  if kind == "unknown" then
    return nil
  end
  local attempts = attempts_from(summary)
  local parts = {}
  if attempts ~= nil then
    table.insert(parts, string.format("搜索 %d 次", attempts))
  end
  local diag = summary.diagnostics
  if type(diag) == "table" and type(diag.adopted) == "number" then
    table.insert(parts, string.format("采用 %d", diag.adopted))
  elseif type(diag) == "table" and type(diag.verified) == "number" then
    table.insert(parts, string.format("核验 %d，采用未知", diag.verified))
  elseif kind == "not_authorized" then
    table.insert(parts, "未授权")
  end
  if #parts == 0 then
    table.insert(parts, text:gsub("^搜索：", ""))
  end
  return table.concat(parts, "，")
end

-- Build the whitelisted summary persisted in history metadata on acceptance only.
function M.to_history_metadata(summary)
  if type(summary) ~= "table" then
    return nil
  end
  local diag = summary.diagnostics
  local meta = {
    version = 1,
    diagnosed = diag ~= nil,
  }
  if type(diag) == "table" then
    for _, key in ipairs({ "search_authorized", "candidates", "verified", "adopted", "blocked_reasons", "review_status", "fallback", "elapsed_ms" }) do
      if diag[key] ~= nil then
        meta[key] = vim.deepcopy(diag[key])
      end
    end
  end
  if type(summary.tool_counts) == "table" then
    meta.tool_counts = vim.deepcopy(summary.tool_counts)
  end
  if type(summary.degrade_codes) == "table" then
    meta.degrade_codes = vim.deepcopy(summary.degrade_codes)
  end
  if type(summary.prompt_version) == "string" then
    meta.prompt_version = summary.prompt_version
  end
  return meta
end

function M.from_history_metadata(meta)
  if type(meta) ~= "table" then
    return nil
  end
  local diag = nil
  local has_diag_field = meta.search_authorized ~= nil or meta.candidates ~= nil or meta.verified ~= nil
    or meta.adopted ~= nil or meta.blocked_reasons ~= nil or meta.review_status ~= nil
    or meta.fallback ~= nil or meta.elapsed_ms ~= nil
  if has_diag_field then
    diag = M.sanitize_diagnostics({
      search_authorized = meta.search_authorized,
      candidates = meta.candidates,
      verified = meta.verified,
      adopted = meta.adopted,
      blocked_reasons = meta.blocked_reasons,
      review_status = meta.review_status,
      fallback = meta.fallback,
      elapsed_ms = meta.elapsed_ms,
    })
  end
  local counts = M.sanitize_tool_counts(meta.tool_counts)
  local codes = sanitize_code_list(meta.degrade_codes)
  local prompt_version = type(meta.prompt_version) == "string" and meta.prompt_version ~= ""
    and #meta.prompt_version <= 64 and meta.prompt_version or nil
  if diag == nil and counts == nil and codes == nil and prompt_version == nil then
    return nil
  end
  return {
    diagnosed = diag ~= nil,
    diagnostics = diag,
    tool_counts = counts,
    degrade_codes = codes,
    prompt_version = prompt_version,
  }
end

return M
