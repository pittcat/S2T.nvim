local recorder = require("s2t.audio.recorder")
local doubao = require("s2t.ai.doubao")
local deepseek = require("s2t.ai.deepseek")
local buffer = require("s2t.util.buffer")
local fs = require("s2t.util.fs")
local log = require("s2t.util.log")
local system_notify = require("s2t.ui.system_notify")
local history = require("s2t.store.history")

local uv = vim.uv or vim.loop

local M = {}

local function memory_config()
  local cfg = require("s2t.config").get()
  local memory = type(cfg.memory) == "table" and cfg.memory or {}
  local mode = memory.mode
  if mode ~= "observe" and mode ~= "active" then
    mode = "off"
  end
  return mode, memory
end

local function maybe_discard_memory(mem, reason)
  if not mem then
    return
  end
  if reason == "cancel" or reason == "bufleave" or reason == "close" then
    pcall(function()
      mem:discard()
    end)
  end
end

local function submit_memory_payload(payload)
  if not payload then
    return
  end
  local _, memory_cfg = memory_config()
  local ok = pcall(function()
    require("s2t.memory.client").learn(memory_cfg, payload, function(learned, learn_err, learned_res)
      if not learned then
        log.warn("Memory", "learn skipped", {
          code = learn_err and learn_err.code or "unknown_error",
        })
        return
      end
      if type(learned_res) == "table" then
        -- Background-only accounting: never echo word forms or sentences to logs.
        local enhanced = type(learned_res.enhanced_candidates) == "table"
          and #learned_res.enhanced_candidates or 0
        local rule_suggestions = type(learned_res.rule_suggestions) == "table"
          and #learned_res.rule_suggestions or 0
        local split_suggestions = type(learned_res.split_suggestions) == "table"
          and #learned_res.split_suggestions or 0
        log.info("Memory", "learn result", {
          mode = learned_res.mode,
          enhancement = learned_res.enhancement,
          candidates = learned_res.candidates,
          enhanced_candidates = enhanced,
          rule_suggestions = rule_suggestions,
          split_suggestions = split_suggestions,
        })
        -- Keep transient suggestions in the current Neovim session only,
        -- isolated per project; never persist word forms.
        local remembered = {}
        for _, item in ipairs(type(learned_res.rule_suggestions) == "table"
          and learned_res.rule_suggestions or {}) do
          if type(item) == "table" then
            remembered[#remembered + 1] = {
              source = item.source,
              target = item.target,
              kind = "rule_suggestion",
              reason = item.reason,
              recommended_match_mode = item.recommended_match_mode,
              occurrences = 1,
            }
          end
        end
        for _, item in ipairs(type(learned_res.enhanced_candidates) == "table"
          and learned_res.enhanced_candidates or {}) do
          if type(item) == "table" then
            remembered[#remembered + 1] = {
              source = item.source,
              target = item.target,
              kind = "suggestion",
              reason = item.reason,
              occurrences = item.occurrences,
            }
          end
        end
        local split_count = 0
        for _, item in ipairs(type(learned_res.split_suggestions) == "table"
          and learned_res.split_suggestions or {}) do
          if type(item) == "table" and type(item.source) == "string" and item.source ~= ""
            and type(item.target) == "string" and item.target ~= "" then
            split_count = split_count + 1
            remembered[#remembered + 1] = {
              source = item.source,
              target = item.target,
              kind = "split_learn",
              reason = item.reason,
              split = {
                rule_id = item.rule_id,
                expected_revision = item.expected_revision,
                candidate_rule_ids = item.candidate_rule_ids,
                proposed_source = item.proposed_source,
                rule_source = item.rule_source,
                old_match_mode = item.old_match_mode,
                proposed_match_mode = item.proposed_match_mode,
                applicable = item.applicable,
              },
            }
          end
        end
        if #remembered > 0 then
          local ok_session, session_mod = pcall(require, "s2t.memory.session")
          if ok_session and type(session_mod.remember_candidates) == "function" then
            local added = session_mod.remember_candidates(
              type(payload) == "table" and payload.project_id or nil, remembered)
            if added > 0 then
              pcall(function()
                local message = string.format("记忆：发现 %d 条候选建议（:S2TMemory 查看）", added)
                if split_count > 0 then
                  message = string.format(
                    "记忆：发现 %d 条候选建议（含 %d 条首字母拆分项，:S2TMemory 查看）", added, split_count)
                end
                require("s2t.ui.notify").info(message)
              end)
            end
          end
        end
      end
    end)
  end)
  if not ok then
    log.warn("Memory", "learn skipped", { code = "cli_unavailable" })
  end
end

local function load_memory_context()
  local ok, context = pcall(require, "s2t.memory.context")
  if ok then
    return context
  end
  return nil
end

---Build caller-supplied P0/P1 context (project/document/session) for one
---correct request. `project` may be pre-resolved at session start.
local function memory_caller_context(origin, memory_cfg, project)
  local context = load_memory_context()
  if not context then
    return {}
  end
  local context_cfg = type(memory_cfg) == "table" and memory_cfg.context or {}
  if type(context_cfg) ~= "table" then
    context_cfg = {}
  end
  local out = {}
  if context_cfg.project ~= false then
    if not project and origin then
      project = context.project_for_origin(origin)
    end
    if project and type(project.id) == "string" and project.id ~= "" then
      out.project_id = project.id
      local revision = context.project_revision(project.id)
      if revision then
        out.project_revision = revision
      end
    end
  end
  if context_cfg.document ~= false and origin and origin.bufnr
    and vim.api.nvim_buf_is_valid(origin.bufnr) then
    local terms = context.document_terms(origin.bufnr)
    if #terms > 0 then
      out.document_terms = terms
    end
  end
  if context_cfg.session ~= false then
    local terms = context.session_terms()
    if #terms > 0 then
      out.session_terms = terms
    end
  end
  return out
end

---Map suggestion byte offsets from the original request text onto the
---displayed text using the applied references; drop suggestions that overlap
---an applied correction.
local function map_suggestions_to_display(suggestions, applied)
  if type(suggestions) ~= "table" or #suggestions == 0 then
    return {}
  end
  local refs = {}
  for _, ref in ipairs(type(applied) == "table" and applied or {}) do
    if type(ref) == "table" and type(ref.source_bytes) == "table"
      and type(ref.source_bytes[1]) == "number" and type(ref.source_bytes[2]) == "number"
      and type(ref.from) == "string" and type(ref.to) == "string" then
      table.insert(refs, ref)
    end
  end
  if #refs == 0 then
    return vim.deepcopy(suggestions)
  end
  table.sort(refs, function(a, b)
    return a.source_bytes[1] < b.source_bytes[1]
  end)
  local out = {}
  for _, suggestion in ipairs(suggestions) do
    local start_pos, end_pos = suggestion.start, suggestion["end"]
    if type(start_pos) == "number" and type(end_pos) == "number" then
      local delta, overlap = 0, false
      for _, ref in ipairs(refs) do
        local ref_start, ref_end = ref.source_bytes[1], ref.source_bytes[2]
        if ref_end <= start_pos then
          delta = delta + (#ref.to - #ref.from)
        elseif ref_start < end_pos then
          overlap = true
          break
        end
      end
      if not overlap then
        local mapped = vim.deepcopy(suggestion)
        mapped.start = start_pos + delta
        mapped["end"] = end_pos + delta
        table.insert(out, mapped)
      end
    end
  end
  return out
end

local function target_change_key(target, origin)
  if type(target) == "table" then
    local loc = type(target.location) == "table" and target.location or {}
    return table.concat({
      tostring(target.surface_id or ""),
      tostring(target.source or ""),
      tostring(loc.type or target.type or ""),
      tostring(loc.pane_id or target.pane_id or ""),
      tostring(target.session_id or ""),
    }, "|")
  end
  return string.format("local:%s:%s",
    tostring(origin and origin.bufnr or 0), tostring(origin and origin.winid or 0))
end

local function agent_anon_target_id(target, origin)
  return vim.fn.sha256("s2t-agent-target:" .. target_change_key(target, origin)):sub(1, 16)
end

local function build_agent_snapshot(ctx, final_text)
  local mode = memory_config()
  if mode ~= "observe" and mode ~= "active" then
    return nil
  end
  final_text = type(final_text) == "string" and final_text or ""
  local out = { mode = mode }
  local project_id = ctx.project_id or (ctx.memory and ctx.memory.project_id)
  if type(project_id) == "string" and project_id ~= "" then
    out.project_id = project_id
  end

  local applied = {}
  if ctx.memory then
    local source = ctx.memory.current_applied
    if type(source) ~= "table" and type(ctx.memory.pending_applied) == "table" then
      source = ctx.memory.pending_applied
    end
    for _, ref in ipairs(type(source) == "table" and source or {}) do
      if #applied >= 200 then
        break
      end
      if type(ref) == "table" and type(ref.from) == "string" and type(ref.to) == "string"
        and type(ref.display_bytes) == "table"
        and type(ref.display_bytes[1]) == "number" and type(ref.display_bytes[2]) == "number" then
        local s, e = ref.display_bytes[1], ref.display_bytes[2]
        if s >= 0 and e > s and e <= #final_text and final_text:sub(s + 1, e) == ref.to then
          local item = {
            from = ref.from,
            to = ref.to,
            display_bytes = { s, e },
            export_model = false,
          }
          if type(ref.source_bytes) == "table"
            and type(ref.source_bytes[1]) == "number" and type(ref.source_bytes[2]) == "number" then
            item.source_bytes = { ref.source_bytes[1], ref.source_bytes[2] }
          end
          table.insert(applied, item)
        end
      end
    end
  end

  local suggestions = {}
  for _, s in ipairs(type(ctx.suggestions) == "table" and ctx.suggestions or {}) do
    if #suggestions >= 200 then
      break
    end
    if type(s) == "table" and type(s.source) == "string" and type(s.target) == "string"
      and type(s.start) == "number" and type(s["end"]) == "number" then
      local start_pos, end_pos = s.start, s["end"]
      if start_pos >= 0 and end_pos > start_pos and end_pos <= #final_text
        and final_text:sub(start_pos + 1, end_pos) == s.source then
        local item = {
          source = s.source,
          target = s.target,
          start = start_pos,
          ["end"] = end_pos,
          export_model = false,
        }
        local origin_kind = s.origin_kind or s.kind
        if type(origin_kind) == "string" then
          item.origin_kind = origin_kind
        end
        table.insert(suggestions, item)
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

local function valid_related_rules(value)
  local out = {}
  if type(value) ~= "table" then
    return #out > 0 and out or nil
  end
  for _, ref in ipairs(value) do
    if type(ref) == "table" and type(ref.id) == "string" and ref.id ~= ""
      and type(ref.revision) == "number" and ref.revision >= 1
      and ref.revision == math.floor(ref.revision) then
      table.insert(out, { id = ref.id, revision = ref.revision })
    end
  end
  return #out > 0 and out or nil
end

---Handle a suggestion action from the confirm window: update the session
---term table, then optionally persist via `memory confirm add` or reject via
---`memory reject-suggestion` (both transactional, best-effort).
local function handle_suggestion_action(memory_cfg, mem, suggestion, action, project_id)
  local context = load_memory_context()
  if action == "accept_once" or action == "accept_always" then
    if context then
      context.add_session_term(project_id, suggestion.source, suggestion.target)
    end
  end
  local db_generation = mem and mem.db_generation or nil
  if type(db_generation) ~= "string" or db_generation == "" then
    if action == "accept_always" or action == "reject" then
      require("s2t.ui.notify").warn("记忆未就绪，未写入规则")
    end
    return
  end
  local client = require("s2t.memory.client")
  if action == "accept_always" then
    local payload = {
      v = 1,
      action = "add",
      db_generation = db_generation,
      source = suggestion.source,
      target = suggestion.target,
      state = "active",
    }
    local related = valid_related_rules(suggestion.related_rules)
    if related then
      payload.related_rules = related
    end
    client.confirm(memory_cfg, payload, function(ok, err, res)
      if not ok then
        require("s2t.ui.notify").warn("写入记忆规则失败（" .. tostring(err and err.code or "unknown_error") .. "），文本已按本次采纳修改")
        return
      end
      require("s2t.ui.notify").info("已写入记忆规则")
    end)
  elseif action == "reject" then
    local payload = {
      v = 1,
      db_generation = db_generation,
      source = suggestion.source,
      target = suggestion.target,
    }
    local related = valid_related_rules(suggestion.related_rules)
    if related then
      payload.related_rules = related
    end
    client.memory(memory_cfg, { "reject-suggestion" }, payload, function(ok, err)
      if not ok then
        require("s2t.ui.notify").warn("拒绝建议失败：" .. tostring(err and err.code or "unknown_error"))
        return
      end
      require("s2t.ui.notify").info("已拒绝该建议")
    end)
  end
end

local function report_memory_warnings(mem)
  if not mem then
    return
  end
  local warnings = {}
  if type(mem.take_warnings) == "function" then
    warnings = mem:take_warnings() or {}
  end
  for _, item in ipairs(warnings) do
    local code = type(item) == "table" and item.code or tostring(item)
    if code == "save_result_unknown" or code == "saved_edit_unlocatable"
      or code == "saved_edit_stale" or code == "overlap_unavailable"
      or code == "exclusion_unavailable" or code == "restore_overlap"
      or code == "restore_stale" or code == "restore_ref_mismatch" then
      pcall(function()
        require("s2t.ui.notify").warn("记忆学习已跳过受影响阶段（" .. tostring(code)
          .. "），请到 :S2TMemory 复核")
      end)
    end
  end
end

local function complete_memory_finish(mem)
  if not mem then
    return
  end
  local pending = mem._pending_finish
  if not pending or (type(mem.has_pending_saves) == "function" and mem:has_pending_saves()) then
    return
  end
  mem._pending_finish = nil
  local payload
  if pending.recorded_only then
    payload = mem:finalize_recorded_payload()
  else
    payload = mem:finalize_payload(pending.final_text)
  end
  report_memory_warnings(mem)
  submit_memory_payload(payload)
end

local function finish_memory_session(mem, final_text, recorded_only)
  if not mem then
    return
  end
  if type(mem.has_pending_saves) == "function" and mem:has_pending_saves() then
    mem._pending_finish = {
      final_text = final_text,
      recorded_only = recorded_only,
    }
    return
  end
  local payload
  if recorded_only then
    payload = mem:finalize_recorded_payload()
  else
    payload = mem:finalize_payload(final_text)
  end
  report_memory_warnings(mem)
  submit_memory_payload(payload)
end

local memory_highlight_ns = vim.api.nvim_create_namespace("s2t-memory")

local function offset_to_row_col(text, offset)
  local row = 0
  local line_start = 1
  while line_start <= offset do
    local nl = text:find("\n", line_start, true)
    if not nl or nl > offset then
      return row, offset - (line_start - 1)
    end
    row = row + 1
    line_start = nl + 1
  end
  return row, 0
end

local function capture_memory_display(ctx, confirm_ui)
  local mem = ctx and ctx.memory
  if not mem or not confirm_ui or type(confirm_ui.get_buf_text) ~= "function" then
    return
  end
  local displayed = confirm_ui.get_buf_text()
  mem:set_before(displayed)
  local _, memory_cfg = memory_config()
  if memory_cfg.highlight == false or not confirm_ui.bufnr or not vim.api.nvim_buf_is_valid(confirm_ui.bufnr) then
    return
  end
  local applied = mem:get_current_applied()
  if #applied == 0 then
    return
  end
  pcall(vim.api.nvim_set_hl, 0, "S2TMemoryChanged", { link = "DiffAdd", default = true })
  for _, ref in ipairs(applied) do
    if type(ref) == "table" and type(ref.display_bytes) == "table" and type(ref.to) == "string" then
      local start_pos, end_pos = ref.display_bytes[1], ref.display_bytes[2]
      local start_row, start_col = offset_to_row_col(displayed, start_pos)
      local end_row, end_col = offset_to_row_col(displayed, end_pos)
      if start_row == end_row then
        pcall(vim.api.nvim_buf_set_extmark, confirm_ui.bufnr, memory_highlight_ns, start_row, start_col, {
          end_row = start_row,
          end_col = end_col,
          hl_group = "S2TMemoryChanged",
          virt_text = { { " ← " .. tostring(ref.from or ""), "Comment" } },
          virt_text_pos = "eol",
        })
      end
    end
  end
end

local function text_preview(text, max_len)
  if type(text) ~= "string" then
    return nil
  end
  max_len = max_len or 120
  local one_line = text:gsub("\n", " ")
  if #one_line <= max_len then
    return one_line
  end
  return one_line:sub(1, max_len) .. "…"
end

local origin_ns = vim.api.nvim_create_namespace("s2t-origin")

local function write_debug_log(message, level)
  if not (log.is_debug_enabled() or log.is_trace_enabled()) then
    return
  end
  local lvl = level or "DEBUG"
  if lvl == "ERROR" then
    log.error("OrchestratorDebug", message)
  elseif lvl == "WARN" then
    log.warn("OrchestratorDebug", message)
  elseif lvl == "INFO" or lvl == "START" then
    log.info("OrchestratorDebug", message)
  else
    log.debug("OrchestratorDebug", message)
  end
end

local function init_debug_session(request_id)
  if not (log.is_debug_enabled() or log.is_trace_enabled()) then
    return
  end
  write_debug_log("========== 调试任务开始 ==========", "START")
  write_debug_log(string.format("环境: development | 项目: S2T.nvim | request_id: %s", request_id or "unknown"), "INFO")
  write_debug_log(string.format("Neovim: %s | 工作目录: %s", vim.version and tostring(vim.version()) or "unknown", vim.fn.getcwd()), "INFO")
end

local function debug_log(module, action, extra)
  -- 通用调试日志函数，记录完整上下文
  local parts = { string.format("%s:%s", module, action) }
  
  -- 添加当前上下文信息
  local current_tab = vim.api.nvim_get_current_tabpage()
  local current_win = vim.api.nvim_get_current_win()
  local current_buf = vim.api.nvim_get_current_buf()
  local cursor = vim.api.nvim_win_get_cursor(current_win)
  table.insert(parts, string.format("cur_tab=%s", current_tab))
  table.insert(parts, string.format("cur_win=%s", current_win))
  table.insert(parts, string.format("cur_buf=%s", current_buf))
  table.insert(parts, string.format("cursor=%s,%s", cursor[1], cursor[2]))
  
  -- 添加额外信息
  if type(extra) == "table" then
    for k, v in pairs(extra) do
      if type(v) == "string" then
        table.insert(parts, string.format("%s=%s", k, v))
      else
        table.insert(parts, string.format("%s=%s", k, tostring(v)))
      end
    end
  elseif extra then
    table.insert(parts, tostring(extra))
  end
  
  write_debug_log(table.concat(parts, " | "))
end

local function log_context(context_name)
  debug_log("context", context_name, {
    tabpage = vim.api.nvim_get_current_tabpage(),
    winid = vim.api.nvim_get_current_win(),
    bufnr = vim.api.nvim_get_current_buf(),
    cursor = table.concat(vim.api.nvim_win_get_cursor(0), ","),
  })
end

local function capture_origin()
  local winid = vim.api.nvim_get_current_win()
  local tabpage = vim.api.nvim_get_current_tabpage()
  local bufnr = vim.api.nvim_get_current_buf()
  local cursor = vim.api.nvim_win_get_cursor(winid)
  local filetype = vim.api.nvim_get_option_value("filetype", { buf = bufnr }) or ""
  -- 钳制行号：headless/缓冲区瞬变场景下 cursor 行可能超出 line_count 导致 set_extmark 报错
  local row = math.max(0, math.min(cursor[1] - 1, vim.api.nvim_buf_line_count(bufnr) - 1))
  local mark_id = vim.api.nvim_buf_set_extmark(bufnr, origin_ns, row, cursor[2], { right_gravity = true })

  debug_log("origin", "capture", {
    winid = winid,
    tabpage = tabpage,
    bufnr = bufnr,
    cursor = table.concat(cursor, ","),
    filetype = filetype,
    mark_id = mark_id,
  })

  return { winid = winid, tabpage = tabpage, bufnr = bufnr, cursor = cursor, mark_id = mark_id }
end

local function clear_origin(origin)
  if not origin then
    return
  end
  write_debug_log(string.format("clear_origin: origin.winid=%s, origin.tabpage=%s",
    tostring(origin.winid), tostring(origin.tabpage)))
  if origin.bufnr and origin.mark_id then
    pcall(vim.api.nvim_buf_del_extmark, origin.bufnr, origin_ns, origin.mark_id)
  end
end

local function resolve_origin_cursor(origin)
  if not origin then
    return nil
  end
  if origin.bufnr and origin.mark_id then
    local ok, pos = pcall(vim.api.nvim_buf_get_extmark_by_id, origin.bufnr, origin_ns, origin.mark_id, {})
    if ok and type(pos) == "table" and pos[1] then
      return { pos[1] + 1, pos[2] }
    end
  end
  return origin.cursor
end

local function goto_origin(origin)
  if not origin then
    return false
  end

  local jumped = false
  if origin.winid and vim.fn.win_gotoid(origin.winid) == 1 then
    jumped = true
  end

  if origin.bufnr and vim.api.nvim_buf_is_valid(origin.bufnr) then
    if not jumped or vim.api.nvim_get_current_buf() ~= origin.bufnr then
      pcall(vim.api.nvim_set_current_buf, origin.bufnr)
    end
  end

  local cursor = resolve_origin_cursor(origin)
  if cursor then
    local line_count = vim.api.nvim_buf_line_count(0)
    local line = math.max(1, math.min(cursor[1], line_count))
    local col = math.max(0, cursor[2] or 0)
    pcall(vim.api.nvim_win_set_cursor, 0, { line, col })
  end

  return true
end

local state = {
  last_audio_path = nil,
  last_text = nil,
  last_history_id = nil,
}

local sessions = {}

-- 存储待确认的转录结果（用户切换到对应 tab 后才显示）
local pending_confirms = {}  -- tabpage -> { text, origin, metadata, timestamp, model_info, target_ctx }

local function release_target_auth(tabpage, target)
  if not target or not target.auth_id then
    return
  end
  pcall(function()
    require("s2t.core.target").release_auth(tabpage, target.auth_id)
  end)
end

local function release_ctx_auth(ctx)
  if not ctx then
    return
  end
  local tab = ctx.origin and ctx.origin.tabpage or ctx.tabpage
  release_target_auth(tab, ctx.target)
end

local function release_session_target(session)
  if session and session.transcribe_target then
    release_target_auth(session.transcribe_target_tab
      or (session.transcribe_origin and session.transcribe_origin.tabpage),
      session.transcribe_target)
    session.transcribe_target = nil
    session.transcribe_target_tab = nil
  end
end

local function sanitize_label(value)
  if type(value) ~= "string" then
    return nil
  end
  return vim.trim((value:gsub("[%c]", " "):gsub("%s+", " ")))
end

local function target_label(target)
  if not target then
    return nil
  end
  if type(target.label) == "string" and target.label ~= "" then
    local cleaned = sanitize_label(target.label)
    if cleaned ~= "" then
      return cleaned
    end
  end
  local source = target.source or ((type(target.location) == "table" and target.location.type == "tmux")
    and (target.host and "ssh" or "tmux") or "cmux")
  if source ~= "cmux" then
    local host = sanitize_label(target.host_label or target.host or "本机") or "本机"
    local loc = type(target.location) == "table" and target.location or {}
    return string.format("%s · %s · %s · %s", host,
      tostring(target.session_name or target.session_title or "?"),
      tostring(target.window_name or target.window_title or "?"),
      tostring(loc.pane_id or target.pane_id or "?"))
  end
  local ok, cmux = pcall(require, "s2t.output.cmux")
  if ok then
    return cmux.format_label(target)
  end
  return tostring(target.surface_id or "")
end

-- 获取或创建 session
local function get_session(tabpage)
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  if sessions[tabpage] then
    return sessions[tabpage]
  end
  local session = {
    recording = nil,
    recording_timer = nil,
    recording_ui = nil,
    transcribe_ui = nil,
    transcribe_job = nil,
    transcribe_audio_path = nil,
    transcribe_cancelled = false,
    deepseek_ui = nil,
    deepseek_job = nil,
    deepseek_cancelled = false,
    deepseek_origin = nil,
    record_origin = nil,
    transcribe_origin = nil,
    transcribe_target = nil,
    transcribe_target_tab = nil,
    transcribe_memory = nil,
    transcribe_memory_handle = nil,
    transcribe_memory_token = 0,
    transcribe_confirm_pending = false,
  }
  sessions[tabpage] = session
  return session
end

local function discard_session_memory(session)
  if not session then
    return
  end
  session.transcribe_confirm_pending = false
  session.transcribe_project = nil
  session.transcribe_memory_caller = nil
  if session.transcribe_memory_handle then
    local handle = session.transcribe_memory_handle
    session.transcribe_memory_handle = nil
    if handle and handle.cancel then
      pcall(handle.cancel)
    end
  end
  if session.transcribe_memory then
    local mem = session.transcribe_memory
    session.transcribe_memory = nil
    pcall(function()
      mem:discard()
    end)
  end
end

local function iter_sessions()
  return next, sessions, nil
end

local function any_recording_session()
  for _, s in iter_sessions() do
    if s.recording then
      return s
    end
  end
  return nil
end

local function stop_timer(timer)
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

local function apply_output(text)
  local cfg = require("s2t.config").get()

  local replaced = false
  if cfg.output.replace_selection then
    replaced = buffer.replace_visual_selection(text)
  end

  if not replaced and cfg.output.insert then
    local ok = buffer.insert_at_cursor(text)
    if not ok then
      buffer.yank_to_register("+", text)
      require("s2t.ui.notify").warn("Buffer is not modifiable. Text copied to clipboard.")
    end
  end

  if cfg.output.yank then
    buffer.yank_to_register(cfg.output.yank_register or "+", text)
  end
end

local function paste_to_origin(origin, text)
  if origin then
    goto_origin(origin)
  end

  local ok = buffer.insert_at_cursor(text)
  if not ok then
    buffer.yank_to_register("+", text)
    require("s2t.ui.notify").warn("Buffer is not modifiable. Text copied to clipboard.")
    return false
  end

  local cfg = require("s2t.config").get()
  if cfg.output.yank then
    buffer.yank_to_register(cfg.output.yank_register or "+", text)
  end
  return true
end

local function wait_for_file_stable(path, cb)
  local tries = 0
  local last_size = -1
  local timer = uv.new_timer()
  timer:start(0, 50, function()
    tries = tries + 1
    local stat = uv.fs_stat(path)
    local size = stat and stat.size or -1
    if size > 0 and size == last_size then
      stop_timer(timer)
      vim.schedule(cb)
      return
    end
    last_size = size
    if tries >= 50 then
      stop_timer(timer)
      vim.schedule(cb)
    end
  end)
end

local function close_recording_ui(session, reason)
  reason = reason or "unknown"
  local session_tab = nil
  for tab, sess in pairs(sessions) do
    if sess == session then
      session_tab = tab
      break
    end
  end
  
  debug_log("recording_ui", "close", {
    session_tab = session_tab or "unknown",
    reason = reason,
    ui_winid = session.recording_ui and session.recording_ui.winid or "nil",
    has_ui_close = session.recording_ui and session.recording_ui.close and true or false,
  })
  
  if session.recording_ui and session.recording_ui.close then
    session.recording_ui.close()
  end
  session.recording_ui = nil
  
  debug_log("recording_ui", "closed", { session_tab = session_tab or "unknown" })
end

local function close_transcribe_ui(session)
  if session.transcribe_ui and session.transcribe_ui.close then
    session.transcribe_ui.close()
  end
  session.transcribe_ui = nil
end

local function close_deepseek_ui(session)
  if session.deepseek_ui and session.deepseek_ui.close then
    session.deepseek_ui.close()
  end
  session.deepseek_ui = nil
end

local function resolve_anchor_winid(origin)
  debug_log("anchor", "resolve", {
    origin_winid = origin and origin.winid or "nil",
    origin_tabpage = origin and origin.tabpage or "nil",
  })

  if origin and origin.winid and vim.api.nvim_win_is_valid(origin.winid) then
    debug_log("anchor", "using_origin_winid", { winid = origin.winid })
    return origin.winid
  end
  local tabpage = origin and origin.tabpage or nil
  if tabpage and vim.api.nvim_tabpage_is_valid(tabpage) then
    local wins = vim.api.nvim_tabpage_list_wins(tabpage)
    debug_log("anchor", "checking_tabpage", {
      tabpage = tabpage,
      wins_count = #wins,
    })
    if wins and #wins > 0 then
      for _, winid in ipairs(wins) do
        if vim.api.nvim_win_is_valid(winid) then
          local bufnr = vim.api.nvim_win_get_buf(winid)
          local buftype = vim.api.nvim_get_option_value("buftype", { buf = bufnr })
          debug_log("anchor", "checking_win", {
            winid = winid,
            buftype = buftype or "nil",
          })
          if buftype ~= "nofile" or tabpage == vim.api.nvim_get_current_tabpage() then
            debug_log("anchor", "selected_win", { winid = winid })
            return winid
          end
        end
      end
      if vim.api.nvim_win_is_valid(wins[1]) then
        debug_log("anchor", "fallback_first_win", { winid = wins[1] })
        return wins[1]
      end
    end
  end
  local cur = vim.api.nvim_get_current_win()
  if cur and vim.api.nvim_win_is_valid(cur) then
    debug_log("anchor", "using_current_win", { winid = cur })
    return cur
  end
  debug_log("anchor", "returning_nil", {})
  return nil
end

local function run_in_origin_context(origin, fn)
  local current_tabpage = vim.api.nvim_get_current_tabpage()
  local current_winid = vim.api.nvim_get_current_win()

  debug_log("context", "run_in_origin", {
    origin_tabpage = origin and origin.tabpage or "nil",
    origin_winid = origin and origin.winid or "nil",
    current_tabpage = current_tabpage,
    current_winid = current_winid,
  })

  local winid = resolve_anchor_winid(origin)

  if origin and origin.tabpage and vim.api.nvim_tabpage_is_valid(origin.tabpage) then
    debug_log("context", "tabpage_check", {
      origin_tab = origin.tabpage,
      current_tab = current_tabpage,
      same_tab = origin.tabpage == current_tabpage,
    })
    if origin.tabpage == current_tabpage then
      debug_log("context", "same_tab_execute_direct", {})
      return fn()
    end
  end

  if winid and vim.api.nvim_win_is_valid(winid) then
    debug_log("context", "using_winid", { winid = winid })
    return vim.api.nvim_win_call(winid, fn)
  end
  debug_log("context", "no_winid_execute_direct", {})
  return fn()
end

local function apply_target(target, text, origin)
  local cfg = require("s2t.config").get()

  local replaced = false
  if target and target.type == "range" then
    local lines = vim.split(text, "\n", { plain = true })
    vim.api.nvim_buf_set_text(
      target.bufnr,
      target.start_row,
      target.start_col,
      target.end_row,
      target.end_col,
      lines
    )
    replaced = true
  elseif target and target.type == "line" then
    vim.api.nvim_buf_set_lines(target.bufnr, target.row, target.row + 1, false, vim.split(text, "\n", { plain = true }))
    replaced = true
  end

  if not replaced then
    return paste_to_origin(origin, text)
  end
  if cfg.output.yank then
    buffer.yank_to_register(cfg.output.yank_register or "+", text)
  end
  return true
end

local function start_recording_ui(session, origin)
  debug_log("recording", "start_ui", {
    session_tab = "dynamic",  -- will be resolved in close_recording_ui
    origin_winid = origin and origin.winid or "nil",
    origin_tabpage = origin and origin.tabpage or "nil",
  })

  local ok, ui = pcall(require, "s2t.ui.nui.recording")
  if ok then
    run_in_origin_context(origin, function()
      session.recording_ui = ui.open({
        on_stop = function()
          debug_log("recording", "on_stop", {})
          vim.schedule(function()
            M.stop_record_and_transcribe()
          end)
        end,
        on_cancel = function()
          debug_log("recording", "on_cancel", {})
          vim.schedule(function()
            M.cancel_recording()
          end)
        end,
      })
      debug_log("recording", "ui_created", {
        ui_winid = session.recording_ui and session.recording_ui.winid or "nil",
      })
    end)
  else
    require("s2t.ui.notify").info("S2T recording...")
  end
end

local function start_transcribe_ui(session, origin)
  local ok, ui = pcall(require, "s2t.ui.nui.progress")
  if ok then
    run_in_origin_context(origin, function()
      session.transcribe_ui = ui.open()
    end)
  else
    require("s2t.ui.notify").info("S2T transcribing...")
  end
end

function M.stop_record_and_transcribe()
  local session = get_session()
  local current_tab = vim.api.nvim_get_current_tabpage()
  
  debug_log("transcribe", "stop_and_transcribe_start", {
    current_tab = current_tab,
    has_recording = session.recording and true or false,
    has_recording_ui = session.recording_ui and true or false,
  })

  if not session.recording then
    require("s2t.ui.notify").warn("No active recording.")
    return
  end

  local rec = session.recording
  session.recording = nil
  close_recording_ui(session, "stop_and_transcribe")
  stop_timer(session.recording_timer)
  session.recording_timer = nil

  recorder.stop(rec)

  local path = rec.path
  local stat = uv.fs_stat(path)
  debug_log("transcribe", "recording_stopped", {
    audio_path = path,
    file_size = stat and stat.size or 0,
    duration = (uv.hrtime() - rec.started_at) / 1e9,
  })

  wait_for_file_stable(path, function()
    local stat = uv.fs_stat(path)
    if not stat or stat.size == 0 then
      local details = rec.stderr_lines and table.concat(rec.stderr_lines, "\n") or ""
      close_transcribe_ui(session)
      clear_origin(session.record_origin)
      session.record_origin = nil
      if vim.fn.has("mac") == 1 then
        require("s2t.ui.notify").error(
          "Recording failed. Check microphone permission for Neovim/Terminal (System Settings → Privacy & Security → Microphone)."
        )
      else
        require("s2t.ui.notify").error("Recording failed. Check sox device/permission.")
      end
      debug_log("transcribe", "recording_failed", {
        error = "empty_file",
        has_stderr = details ~= "",
      })
      return
    end
    debug_log("transcribe", "file_ready", {
      audio_path = path,
      size = stat.size,
    })

    -- 静音自检：麦克风未授权/输入设备无信号时，sox 产出的 WAV 有长度但全是零，
    -- 豆包会返回 20000003 no valid speech。这里提前拦截并给出可诊断的原因。
    local peak = recorder.peak_level(path)
    debug_log("transcribe", "peak_level", { peak = peak or -1 })
    if peak and peak < 0.0005 then
      close_transcribe_ui(session)
      clear_origin(session.record_origin)
      session.record_origin = nil
      local msg
      if vim.fn.has("mac") == 1 then
        msg = "S2T: 录到的是静音（未采集到任何声音），已跳过转写。\n"
          .. "请检查：系统设置→隐私与安全性→麦克风 是否允许你的终端程序（Ghostty/Terminal/iTerm）；"
          .. "若在 tmux 中运行，tmux server 必须由同一个终端启动，否则 macOS 会静默拒绝麦克风。"
      else
        msg = "S2T: 录到的是静音（未采集到任何声音），已跳过转写。请检查麦克风权限与默认输入设备。"
      end
      require("s2t.ui.notify").error(msg)
      system_notify.transcription_result(false, { path = path, error = "silent_recording" })
      -- 与正常失败路径保持一致：save_audio_files=false 时不留废弃 WAV
      local cleanup_cfg = require("s2t.config").get()
      if cleanup_cfg.audio and not cleanup_cfg.audio.save_audio_files and fs.exists(path) then
        fs.unlink(path)
      end
      return
    end

    M.transcribe_wav(path, { origin = session.record_origin })
    session.record_origin = nil
  end)
end

function M.cancel_recording()
  local session = get_session()
  local current_tab = vim.api.nvim_get_current_tabpage()
  
  debug_log("recording", "cancel_start", {
    current_tab = current_tab,
    has_recording = session.recording and true or false,
  })

  if not session.recording then
    require("s2t.ui.notify").warn("No active recording.")
    return
  end

  local rec = session.recording
  session.recording = nil
  close_recording_ui(session, "cancel")
  stop_timer(session.recording_timer)
  session.recording_timer = nil

  recorder.stop(rec)

  local path = rec.path
  debug_log("recording", "cancelled", {
    audio_path = path,
  })

  clear_origin(session.record_origin)
  session.record_origin = nil

  if path and fs.exists(path) then
    fs.unlink(path)
  end

  require("s2t.ui.notify").info("Recording cancelled")
end

function M.toggle_record()
  local session = get_session()
  local current_tab = vim.api.nvim_get_current_tabpage()

  -- 如果是新录音，初始化调试日志会话
  if not session.recording then
    local request_id = require("s2t.util.uuid").v4()
    init_debug_session(request_id)
    write_debug_log(string.format("toggle_record() → 开始新录音 | request_id=%s | tabpage=%s", request_id, current_tab), "INFO")
  end

  debug_log("recording", "toggle", {
    current_tab = current_tab,
    action = session.recording and "stop" or "start",
    has_recording = session.recording and true or false,
    has_transcribe_job = session.transcribe_job and true or false,
  })

  if session.transcribe_job then
    write_debug_log("toggle_record() → 拒绝: 正在转录中", "WARN")
    require("s2t.ui.notify").warn("S2T is busy (transcribing in this tab).")
    return
  end

  if not session.recording then
    local other_recording = any_recording_session()
    if other_recording then
      write_debug_log("toggle_record() → 拒绝: 其他标签页正在录音", "WARN")
      require("s2t.ui.notify").warn("S2T is busy (recording in another tab).")
      return
    end

    session.record_origin = capture_origin()
    write_debug_log("toggle_record() → 调用 recorder.start()", "DEBUG")
    local ok, rec = pcall(recorder.start)
    if not ok then
      clear_origin(session.record_origin)
      session.record_origin = nil
      debug_log("recording", "start_failed", { error = tostring(rec) })
      write_debug_log(string.format("toggle_record() → 录音启动失败: %s", tostring(rec)), "ERROR")
      require("s2t.ui.notify").error(tostring(rec))
      return
    end

    session.recording = rec
    state.last_audio_path = rec.path
    state.last_text = nil

    debug_log("recording", "started", {
      audio_path = rec.path,
      job_id = rec.job and rec.job.id or "nil",
      pid = rec.job and rec.job.pid or "nil",
    })
    write_debug_log(string.format("toggle_record() → 录音已启动 | path=%s | pid=%s", rec.path, rec.job and rec.job.pid or "nil"), "INFO")

    start_recording_ui(session, session.record_origin)

    session.recording_timer = uv.new_timer()
    session.recording_timer:start(0, 500, function()
      vim.schedule(function()
        if not session.recording then
          return
        end
        local rec = session.recording
        -- sox 进程已退出（权限被拒/设备异常/崩溃）但 session 标志仍挂着：
        -- 清理状态并报错，否则用户再按 <leader>sr 会永远静默无反应
        if rec.exit_code ~= nil or rec.exit_signal ~= nil then
          session.recording = nil
          stop_timer(session.recording_timer)
          session.recording_timer = nil
          close_recording_ui(session, "recorder_exited")
          local origin = session.record_origin
          session.record_origin = nil
          clear_origin(origin)
          local details = table.concat(rec.stderr_lines or {}, "\n")
          require("s2t.ui.notify").error(
            details ~= "" and details or "Recording process exited unexpectedly"
          )
          return
        end
        local elapsed = (uv.hrtime() - rec.started_at) / 1e9
        if session.recording_ui and session.recording_ui.update then
          session.recording_ui.update(elapsed, rec.path)
        end
      end)
    end)
    return
  end

  -- 已在录音：再次按下 <leader>sr 即停止并转写
  -- （录音弹窗可能已被关闭，不能把 q 当作唯一停止途径，否则 sox 会孤儿化）
  write_debug_log("toggle_record() → 已在录音，停止并转写", "INFO")
  M.stop_record_and_transcribe()
end

function M.transcribe_last()
  if not state.last_audio_path or not fs.exists(state.last_audio_path) then
    require("s2t.ui.notify").warn("No last audio file found.")
    return
  end
  M.transcribe_wav(state.last_audio_path, { origin = capture_origin() })
end

local function build_analyze_candidates(res, snapshot, memory_session)
  local candidates = {}
  local seen = {}
  local raw = type(res.raw_changes) == "table" and res.raw_changes or {}
  local function add_candidate(decision, edit)
    local source = type(decision.from) == "string" and decision.from or nil
    local target = type(decision.to) == "string" and decision.to or nil
    if not source or not target or source == "" or target == "" or source == target then
      return
    end
    local key = source .. "\0" .. target
    if seen[key] then
      return
    end
    seen[key] = true
    candidates[#candidates + 1] = {
      source = source,
      target = target,
      reason = decision.reason,
      edit = edit,
      analysis_before = snapshot.before,
      analysis_after = snapshot.after,
    }
  end
  local function edit_from_ranges(bstart, bend, astart, aend)
    if type(bstart) ~= "number" or type(bend) ~= "number"
      or type(astart) ~= "number" or type(aend) ~= "number" then
      return nil
    end
    if bstart < 0 or bend > #snapshot.before or astart < 0 or aend > #snapshot.after
      or bend < bstart or aend < astart then
      return nil
    end
    return {
      start_pos = astart,
      end_pos = aend,
      replacement = snapshot.before:sub(bstart + 1, bend),
      original = snapshot.after:sub(astart + 1, aend),
      after_text = snapshot.after,
      stage = memory_session and memory_session.current_stage or "asr",
    }
  end
  for _, decision in ipairs(type(res.decisions) == "table" and res.decisions or {}) do
    if type(decision) == "table" and decision.kind == "candidate" then
      local astart, aend, bstart, bend = math.huge, -1, math.huge, -1
      local have_change = false
      for _, id in ipairs(type(decision.change_ids) == "table" and decision.change_ids or {}) do
        local change = raw[(tonumber(id) or -1) + 1]
        if type(change) == "table" and type(change.after_bytes) == "table"
          and type(change.before_bytes) == "table" then
          have_change = true
          astart = math.min(astart, change.after_bytes[1])
          aend = math.max(aend, change.after_bytes[2])
          bstart = math.min(bstart, change.before_bytes[1])
          bend = math.max(bend, change.before_bytes[2])
        end
      end
      if not have_change and type(decision.after_bytes) == "table"
        and type(decision.before_bytes) == "table" then
        astart, aend = decision.after_bytes[1], decision.after_bytes[2]
        bstart, bend = decision.before_bytes[1], decision.before_bytes[2]
        have_change = true
      end
      if have_change then
        add_candidate(decision, edit_from_ranges(bstart, bend, astart, aend))
      end
    end
  end
  -- Optional read-only rule suggestions from analyze (case/format
  -- normalization hints) are also presented as explainable candidates.
  for _, item in ipairs(type(res.rule_suggestions) == "table" and res.rule_suggestions or {}) do
    if type(item) == "table" and type(item.source) == "string" then
      local edit = nil
      if type(item.before_bytes) == "table" and type(item.after_bytes) == "table" then
        edit = edit_from_ranges(item.before_bytes[1], item.before_bytes[2],
          item.after_bytes[1], item.after_bytes[2])
      end
      add_candidate({
        from = item.source,
        to = item.target,
        reason = item.reason or "rule_suggestion",
      }, edit)
    end
  end
  -- Split-first-letter hints expand an existing confirmed rule; they carry no
  -- database rule id in analyze and never save through confirm add.
  for _, item in ipairs(type(res.split_suggestions) == "table" and res.split_suggestions or {}) do
    if type(item) == "table" and type(item.source) == "string" and item.source ~= ""
      and type(item.target) == "string" and item.target ~= "" then
      local key = "split\0" .. item.source .. "\0" .. item.target
      if not seen[key] then
        seen[key] = true
        candidates[#candidates + 1] = {
          kind = "split_analyze",
          source = item.source,
          target = item.target,
          reason = item.reason,
          joined_source = item.joined_source,
          proposed_source = item.proposed_source,
          analysis_before = snapshot.before,
          analysis_after = snapshot.after,
        }
      end
    end
  end
  return candidates
end

local function do_open_confirm(ctx, text, opts)
  opts = opts or {}
  local origin = ctx.origin
  local ok_confirm, confirm_mod = pcall(require, "s2t.ui.nui.confirm")
  if not ok_confirm then
    if ctx.target then
      buffer.yank_to_register("+", text)
      require("s2t.ui.notify").warn("No confirmation UI; result copied to clipboard and not sent")
    end
    release_ctx_auth(ctx)
    clear_origin(origin)
    debug_log("transcribe", "confirm_module_not_found", {})
    return nil
  end

  local origin_tab = origin and origin.tabpage
  local is_remote = ctx.target ~= nil
  local enter = opts.enter
  if enter == nil then
    enter = true
  end

  local memory_mode, memory_cfg = memory_config()
  local replacements = {}
  if ctx.memory then
    -- Capture the actual displayed text before the confirm window is built so
    -- applied refs and the shared replacement list use the same snapshot.
    ctx.memory:set_before(text)
    replacements = ctx.memory:get_current_applied()
  end
  local suggestions = type(ctx.suggestions) == "table" and ctx.suggestions or {}

  local confirm_ui = nil
  local analysis_token = 0
  local last_candidate_sig = nil

  local function has_live_confirm()
    if not confirm_ui then
      return false
    end
    if type(confirm_ui.is_alive) == "function" then
      return confirm_ui.is_alive()
    end
    if type(confirm_ui.is_alive) == "function" then
      return confirm_ui.is_alive()
    end
    return true
  end

  local function open_split_preview_window(split_candidates, sample_text, mem)
    if #split_candidates == 0 then
      return
    end
    local split_mod = require("s2t.ui.nui.memory_split_preview")
    local handle
    handle = split_mod.open({
      cfg = memory_cfg,
      db_generation = mem.db_generation,
      candidates = split_candidates,
      sample_text = sample_text,
      on_close = function()
        if ctx.preview_handle == handle then
          ctx.preview_handle = nil
        end
      end,
    })
    ctx.preview_handle = handle
  end

  local function resolve_and_open_splits(raw_splits, sample_text, mem)
    if #raw_splits == 0 then
      return
    end
    local needs_lookup = false
    for _, item in ipairs(raw_splits) do
      if not item.rule_id then
        needs_lookup = true
      end
    end
    local function finish(rules)
      local resolved = {}
      local function step(index)
        if index > #raw_splits then
          open_split_preview_window(resolved, sample_text, mem)
          return
        end
        local item = raw_splits[index]
        if type(item.rule_id) == "string" and item.rule_id ~= "" then
          resolved[#resolved + 1] = {
            rule_id = item.rule_id,
            source = item.source,
            target = item.target,
            reason = item.reason,
          }
          step(index + 1)
          return
        end
        local joined = type(item.joined_source) == "string" and item.joined_source:lower() or ""
        local matched = {}
        for _, rule in ipairs(rules or {}) do
          if type(rule.source) == "string" and rule.source:lower() == joined
            and rule.target == item.target and rule.state == "active" then
            matched[#matched + 1] = rule
          end
        end
        if #matched == 1 then
          resolved[#resolved + 1] = {
            rule_id = matched[1].id,
            expected_revision = matched[1].revision,
            source = item.source,
            target = item.target,
            reason = item.reason,
          }
          step(index + 1)
        elseif #matched > 1 then
          local choices = {}
          for _, rule in ipairs(matched) do
            choices[#choices + 1] = string.format("%s  %s (%s) rev=%s",
              tostring(rule.id), tostring(rule.source), tostring(rule.match_mode), tostring(rule.revision))
          end
          choices[#choices + 1] = "跳过该条"
          vim.ui.select(choices, {
            prompt = string.format("拆分来源 %s 匹配到多条活动规则，请明确选择关联规则：", tostring(item.source)),
          }, function(choice)
            if type(choice) == "string" and choice ~= "跳过该条" then
              local idx = nil
              for i, label in ipairs(choices) do
                if label == choice then idx = i break end
              end
              local picked = idx and matched[idx] or nil
              if picked then
                resolved[#resolved + 1] = {
                  rule_id = picked.id,
                  expected_revision = picked.revision,
                  source = item.source,
                  target = item.target,
                  reason = item.reason,
                }
              end
            end
            step(index + 1)
          end)
        else
          require("s2t.ui.notify").info(string.format(
            "拆分建议 %s → %s 未匹配到活动规则，已跳过预览", tostring(item.joined_source), tostring(item.target)))
          step(index + 1)
        end
      end
      step(1)
    end
    if not needs_lookup then
      finish(nil)
      return
    end
    local client = require("s2t.memory.client")
    client.memory(memory_cfg, { "list", "--state", "active" }, function(ok, err, res)
      if not has_live_confirm() or ctx.memory:is_discarded() or ctx.memory:is_submitted() then
        return
      end
      if not ok or type(res) ~= "table" then
        require("s2t.ui.notify").warn("读取活动规则失败（"
          .. tostring(err and err.code or "unknown_error") .. "），无法预览拆分建议")
        return
      end
      finish(type(res.rules) == "table" and res.rules or {})
    end)
  end

  local function open_regular_preview(regular_list, sample_text, mem)
    local preview_mod = require("s2t.ui.nui.memory_preview")
    local handle
    handle = preview_mod.open({
      cfg = memory_cfg,
      db_generation = mem.db_generation,
      candidates = regular_list,
      sample_text = sample_text,
      save_fn = function(candidate, request, cb)
        local pid = nil
        local stage = mem.current_stage or "asr"
        if mem and not mem:is_discarded() and not mem:is_submitted() then
          local edit = nil
          if type(candidate.edit) == "table" then
            local source_edit = candidate.edit
            edit = {
              start_pos = source_edit.start_pos,
              end_pos = source_edit.end_pos,
              replacement = source_edit.replacement,
              original = source_edit.original,
              after_text = source_edit.after_text,
              stage = source_edit.stage or stage,
              source = candidate.source,
              target = candidate.target,
            }
          end
          pid = mem:begin_pending_save({
            source = candidate.source,
            target = candidate.target,
            stage = stage,
            edit = edit,
          })
        end
        local client = require("s2t.memory.client")
        local ok_call = pcall(function()
          client.confirm(memory_cfg, request, function(ok, err, res)
            local outcome = preview_mod.classify(ok, err, res)
            local mapped = outcome.status == "success" and "success"
              or (outcome.status == "unknown" and "unknown" or "failure")
            if pid then
              mem:resolve_pending_save(pid, mapped, { stage = stage })
              complete_memory_finish(mem)
            end
            if type(cb) == "function" then
              pcall(cb, outcome)
            end
          end)
        end)
        if not ok_call then
          if pid then
            mem:resolve_pending_save(pid, "unknown", { stage = stage })
            complete_memory_finish(mem)
          end
          if type(cb) == "function" then
            pcall(cb, { status = "unknown", code = "cli_unavailable" })
          end
        end
      end,
      on_close = function()
        if ctx.preview_handle == handle then
          ctx.preview_handle = nil
        end
      end,
    })
    ctx.preview_handle = handle
  end

  local function open_preview(payload)
    if not ctx.memory or not payload or type(payload.candidates) ~= "table"
      or #payload.candidates == 0 then
      return
    end
    if ctx.memory:is_discarded() or ctx.memory:is_submitted() then
      return
    end
    if ctx.preview_handle and type(ctx.preview_handle.is_alive) == "function"
      and ctx.preview_handle:is_alive() then
      return
    end
    local mem = ctx.memory
    local split_list, regular_list = {}, {}
    for _, item in ipairs(payload.candidates) do
      if type(item) == "table" and item.kind == "split_analyze" then
        split_list[#split_list + 1] = item
      else
        regular_list[#regular_list + 1] = item
      end
    end
    local first = payload.candidates[1]
    local sample_text = type(first) == "table" and first.analysis_before or mem.before or payload.text
    if #split_list > 0 and #regular_list == 0 then
      resolve_and_open_splits(split_list, sample_text, mem)
      return
    end
    if #split_list > 0 and #regular_list > 0 then
      vim.ui.select({
        string.format("首字母拆分建议（%d 条，扩展已有规则）", #split_list),
        string.format("普通手改规则（%d 条）", #regular_list),
      }, { prompt = "选择要预览的候选类型：" }, function(choice)
        if not has_live_confirm() then return end
        if ctx.preview_handle and type(ctx.preview_handle.is_alive) == "function"
          and ctx.preview_handle:is_alive() then
          return
        end
        if type(choice) == "string" and choice:find("首字母拆分", 1, true) then
          resolve_and_open_splits(split_list, sample_text, mem)
        elseif type(choice) == "string" and choice:find("普通手改", 1, true) then
          open_regular_preview(regular_list, sample_text, mem)
        end
      end)
      return
    end
    open_regular_preview(regular_list, sample_text, mem)
  end

  local function run_analyze(current_text, version)
    if not ctx.memory or memory_mode == "off" or not confirm_ui then
      return
    end
    local mem = ctx.memory
    if mem:is_discarded() or mem:is_submitted() then
      return
    end
    if mem.current_stage ~= "asr" then
      return
    end
    if not has_live_confirm() then
      return
    end
    analysis_token = analysis_token + 1
    local token = analysis_token
    local snapshot, err = mem:analysis_snapshot(current_text)
    if not snapshot then
      if type(confirm_ui.set_candidates) == "function" then
        confirm_ui.set_candidates({}, err)
      end
      return
    end
    if snapshot.before == snapshot.after then
      if type(confirm_ui.set_candidates) == "function" then
        confirm_ui.set_candidates({}, nil)
      end
      last_candidate_sig = nil
      return
    end
    local okc, client = pcall(require, "s2t.memory.client")
    if not okc or type(client.analyze) ~= "function" then
      if type(confirm_ui.set_candidates) == "function" then
        confirm_ui.set_candidates({}, "cli_unavailable")
      end
      return
    end
    client.analyze(memory_cfg, snapshot, function(ok, analyze_err, res)
      if token ~= analysis_token or not has_live_confirm() then
        return
      end
      if not ok or type(res) ~= "table" then
        if type(confirm_ui.set_candidates) == "function" then
          confirm_ui.set_candidates({}, "analyze_" .. tostring(analyze_err and analyze_err.code or "failed"))
        end
        return
      end
      local candidates = build_analyze_candidates(res, snapshot, mem)
      if #candidates > 0 then
        if type(confirm_ui.set_candidates) == "function" then
          confirm_ui.set_candidates(candidates, nil)
        end
        local sig = tostring(#candidates) .. ":" .. candidates[1].source .. ":" .. candidates[1].target
        if last_candidate_sig ~= sig then
          last_candidate_sig = sig
          require("s2t.ui.notify").info(string.format(
            "发现 %d 条可保存的手改候选（gr 预览，明确保存后才写入）", #candidates))
        end
      else
        local reason = "no_candidate"
        for _, decision in ipairs(type(res.decisions) == "table" and res.decisions or {}) do
          if type(decision) == "table" and decision.kind ~= "candidate"
            and type(decision.reason) == "string" and decision.reason ~= "" then
            reason = decision.reason
            break
          end
        end
        if type(confirm_ui.set_candidates) == "function" then
          confirm_ui.set_candidates({}, reason)
        end
        last_candidate_sig = nil
      end
    end)
  end

  local function close_preview()
    if ctx.preview_handle then
      local preview = ctx.preview_handle
      ctx.preview_handle = nil
      if type(preview.close) == "function" then
        pcall(preview.close, preview)
      end
    end
  end

  local shared_opts = {
    replacements = replacements,
    suggestions = suggestions,
    suggestions_enabled = memory_cfg.suggestions ~= false,
    show_highlight = memory_cfg.highlight ~= false,
    format_fn = ctx.memory_format_fn,
    on_restore_once = function(hit, restore, invalid)
      if not ctx.memory then
        return true
      end
      if restore then
        return ctx.memory:restore_once(hit.ref)
      end
      if hit and hit.ref then
        ctx.memory:undo_restore(hit.ref.occurrence_id)
      end
      return true
    end,
    on_excluded_edits = function(list, invalid)
      if ctx.memory then
        ctx.memory:set_excluded_edits(list)
        if type(ctx.memory.set_stage_skip) == "function" then
          ctx.memory:set_stage_skip(invalid and "exclusion_unavailable" or nil)
        end
      end
    end,
    -- Excluded edits are synchronized as a revalidated list (positions follow
    -- extmarks through user edits/undo), so no per-edit append is needed.
    on_excluded_edit = nil,
    on_suggestion = function(suggestion, action)
      local _, suggestion_memory_cfg = memory_config()
      handle_suggestion_action(suggestion_memory_cfg, ctx.memory, suggestion, action, ctx.project_id)
    end,
    on_edit_settled = run_analyze,
    on_preview_request = open_preview,
    on_before_accept = function()
      if ctx.memory and confirm_ui and type(confirm_ui.get_excluded_edits) == "function" then
        ctx.memory:set_excluded_edits(confirm_ui:get_excluded_edits())
      end
    end,
  }

  if not is_remote then
    confirm_ui = confirm_mod.open({
      title = opts.title or string.format(" Trans (Enter paste | y copy | p polish | q cancel) %s ",
        opts.model_info or ""),
      text = text,
      enter = enter,
      suggestions = shared_opts.suggestions,
      replacements = shared_opts.replacements,
      suggestions_enabled = shared_opts.suggestions_enabled,
      show_highlight = shared_opts.show_highlight,
      format_fn = shared_opts.format_fn,
      on_restore_once = shared_opts.on_restore_once,
      on_excluded_edits = shared_opts.on_excluded_edits,
      on_excluded_edit = shared_opts.on_excluded_edit,
      on_suggestion = shared_opts.on_suggestion,
      on_edit_settled = shared_opts.on_edit_settled,
      on_preview_request = shared_opts.on_preview_request,
      on_before_accept = shared_opts.on_before_accept,
      on_accept = function(final_text)
        debug_log("confirm", "accept", {
          text_len = #final_text,
          origin_tabpage = origin_tab or "nil",
        })
        if confirm_ui and confirm_ui.close then
          confirm_ui.close()
        end
        local inserted = paste_to_origin(origin, final_text)
        clear_origin(origin)
        require("s2t.ui.notify").info("S2T pasted")
        if ctx.memory then
          if inserted then
            finish_memory_session(ctx.memory, final_text, false)
          else
            ctx.memory:discard()
          end
        end
      end,
      on_polish = function(final_text)
        local snapshot = build_agent_snapshot(ctx, final_text)
        debug_log("confirm", "polish", {
          text_len = #final_text,
          origin_tabpage = origin_tab or "nil",
        })
        if confirm_ui and confirm_ui.close then
          confirm_ui.close()
        end
        if ctx.memory then
          ctx.memory:on_polish(final_text)
        end
        ctx.suggestions = nil
        M._polish_vibe(final_text, { type = "cursor" }, {
          origin = origin,
          source_history_id = ctx.source_history_id,
          memory_session = ctx.memory,
          pre_polish_text = final_text,
          agent_snapshot = snapshot,
          agent_window_key = tostring(ctx),
          agent_target_id = agent_anon_target_id(ctx.target, origin),
          agent_entry = "confirm_local",
        })
      end,
      on_cancel = function()
        debug_log("confirm", "cancel", {
          origin_tabpage = origin_tab or "nil",
        })
        if confirm_ui and confirm_ui.close then
          confirm_ui.close()
        end
        clear_origin(origin)
        require("s2t.ui.notify").info("Canceled")
      end,
      on_close = function(reason)
        close_preview()
        maybe_discard_memory(ctx.memory, reason)
      end,
    })
    return confirm_ui
  end

  local remote_opts = {
    target = ctx.target,
    tabpage = origin_tab,
    timeout_ms = ctx.timeout_ms,
    transport = ctx.transport,
    adapter = ctx.adapter,
    on_result = function(result, action, final_text)
      if result and (result.ok or result.status == "filled" or result.status == "submitted") then
        release_ctx_auth(ctx)
        clear_origin(origin)
        log.info("Orchestrator", "remote confirmation succeeded", {
          action = action,
          status = result.status,
          text_len = final_text and #final_text or 0,
        })
      end
      -- Learning is stricter than UI success: accepted/unknown/failed are
      -- never terminal for memory, even when a callback carries ok=true.
      if result and (result.status == "filled" or result.status == "submitted") then
        finish_memory_session(ctx.memory, final_text or "", false)
      end
    end,
    on_cancel = function()
      if ctx.memory then
        ctx.memory:discard()
      end
      release_ctx_auth(ctx)
      clear_origin(origin)
      require("s2t.ui.notify").info("Canceled")
    end,
    on_polish = function(final_text, selected_target)
      if selected_target then
        ctx.target = vim.deepcopy(selected_target)
      end
      local snapshot = build_agent_snapshot(ctx, final_text)
      if ctx.memory then
        ctx.memory:on_polish(final_text)
      end
      ctx.suggestions = nil
      M._polish_vibe(final_text, { type = "cursor" }, {
        origin = origin,
        source_history_id = ctx.source_history_id,
        confirm_ctx = ctx,
        pre_polish_text = final_text,
        agent_snapshot = snapshot,
        agent_window_key = tostring(ctx),
        agent_target_id = agent_anon_target_id(ctx.target, origin),
        agent_entry = "confirm_remote",
      })
    end,
    on_close = function(reason)
      close_preview()
      maybe_discard_memory(ctx.memory, reason)
    end,
  }

  confirm_ui = confirm_mod.open({
    title = opts.title,
    text = text,
    enter = enter,
    remote = remote_opts,
    deps = ctx.deps,
    suggestions = shared_opts.suggestions,
    replacements = shared_opts.replacements,
    suggestions_enabled = shared_opts.suggestions_enabled,
    show_highlight = shared_opts.show_highlight,
    format_fn = shared_opts.format_fn,
    on_restore_once = shared_opts.on_restore_once,
    on_excluded_edits = shared_opts.on_excluded_edits,
    on_excluded_edit = shared_opts.on_excluded_edit,
    on_suggestion = shared_opts.on_suggestion,
    on_edit_settled = shared_opts.on_edit_settled,
    on_preview_request = shared_opts.on_preview_request,
    on_before_accept = shared_opts.on_before_accept,
  })
  return confirm_ui
end

local function open_confirm_entry(ctx, text, opts)
  opts = opts or {}
  local origin = ctx.origin
  local origin_tab = origin and origin.tabpage or (ctx.target and ctx.tabpage)
  if not origin_tab or not vim.api.nvim_tabpage_is_valid(origin_tab) then
    release_ctx_auth(ctx)
    clear_origin(origin)
    require("s2t.ui.notify").warn("Original tab closed; result not sent")
    return nil
  end
  local current_tab = vim.api.nvim_get_current_tabpage()
  if origin_tab ~= current_tab then
    pending_confirms[origin_tab] = {
      text = text,
      origin = origin,
      metadata = opts.metadata,
      model_info = opts.model_info,
      source_history_id = ctx.source_history_id,
      target_ctx = ctx,
      title = opts.title,
      timestamp = os.time(),
    }
    return nil
  end
  return run_in_origin_context(origin, function()
    return do_open_confirm(ctx, text, opts)
  end)
end

function M.transcribe_wav(path, opts)
  opts = opts or {}
  local origin_tabpage = (opts.origin and opts.origin.tabpage) or vim.api.nvim_get_current_tabpage()
  local session = get_session(origin_tabpage)

  write_debug_log(string.format("transcribe_wav() → 开始转录 | path=%s | tabpage=%s", path, origin_tabpage), "INFO")

  debug_log("transcribe", "start", {
    audio_path = path,
    origin_tabpage = origin_tabpage,
    current_tabpage = vim.api.nvim_get_current_tabpage(),
  })

  if session.transcribe_job then
    clear_origin(opts.origin)
    debug_log("transcribe", "already_transcribing", { tabpage = origin_tabpage })
    write_debug_log("transcribe_wav() → 拒绝: 已在转录中", "WARN")
    require("s2t.ui.notify").warn("Already transcribing in this tab.")
    return
  end

  session.transcribe_origin = opts.origin or capture_origin()
  if not opts.local_only then
    local ok_target, target_mod = pcall(require, "s2t.core.target")
    if ok_target and target_mod and target_mod.snapshot then
      session.transcribe_target = target_mod.snapshot(origin_tabpage)
      session.transcribe_target_tab = origin_tabpage
    else
      session.transcribe_target = nil
      session.transcribe_target_tab = nil
    end
  else
    session.transcribe_target = nil
    session.transcribe_target_tab = nil
  end

  local stat = uv.fs_stat(path)
  write_debug_log(string.format("transcribe_wav() → 音频文件信息 | size=%d bytes", stat and stat.size or 0), "DEBUG")
  log.info("Orchestrator", "transcription start", {
    audio_path = path,
    size = stat and stat.size or nil,
  })

  local memory_mode, memory_cfg = memory_config()
  session.transcribe_memory_token = (session.transcribe_memory_token or 0) + 1
  local memory_token = session.transcribe_memory_token
  discard_session_memory(session)
  if memory_mode ~= "off" then
    local memory_session_mod = require("s2t.memory.session")
    local project = nil
    local context = load_memory_context()
    local context_cfg = type(memory_cfg.context) == "table" and memory_cfg.context or {}
    if context and context_cfg.project ~= false then
      project = context.project_for_origin(session.transcribe_origin)
    end
    session.transcribe_project = project
    session.transcribe_memory = memory_session_mod.new({
      created_at = memory_session_mod.utc_now(),
      project_id = project and project.id or nil,
    })
  end

  session.transcribe_cancelled = false
  session.transcribe_audio_path = path
  start_transcribe_ui(session, session.transcribe_origin)
  if session.transcribe_ui and session.transcribe_ui.set_status then
    session.transcribe_ui.set_status("Starting transcription…")
  end

  local cfg = require("s2t.config").get()

  write_debug_log(string.format("transcribe_wav() → 调用 doubao.transcribe_wav() | url=%s | resource_id=%s",
    cfg.doubao and cfg.doubao.url or "nil",
    cfg.doubao and cfg.doubao.resource_id or "nil"), "INFO")

  session.transcribe_job = doubao.transcribe_wav(path, {
    on_status = function(msg)
      if session.transcribe_ui and session.transcribe_ui.set_status then
        session.transcribe_ui.set_status(msg)
      end
    end,
    on_partial = function(text)
      if session.transcribe_ui and session.transcribe_ui.update_partial then
        session.transcribe_ui.update_partial(text)
      end
    end,
    on_final = function(text, metadata)
      if session.transcribe_cancelled then
        discard_session_memory(session)
        return
      end
      debug_log("transcribe", "on_final", {
        text_len = #text,
        duration = metadata and metadata.duration or "nil",
        origin_tabpage = session.transcribe_origin and session.transcribe_origin.tabpage or "nil",
      })

      state.last_text = text
      close_transcribe_ui(session)

      local item = history.add({
        text = text,
        provider = "doubao",
        task_type = "raw",
        language = cfg.doubao.language,
        duration = metadata and metadata.duration or nil,
        audio_path = cfg.audio.save_audio_files and path or nil,
        metadata = metadata,
      })
      state.last_history_id = item and item.id or nil

      session.transcribe_job = nil
      session.transcribe_audio_path = nil

      if not cfg.audio.save_audio_files then
        fs.unlink(path)
      end

      system_notify.transcription_result(true, { path = path })

      local origin = session.transcribe_origin
      session.transcribe_origin = nil
      local request_target = session.transcribe_target
      session.transcribe_target = nil
      session.transcribe_target_tab = nil
      local memory_session = session.transcribe_memory
      session.transcribe_memory = nil
      session.transcribe_memory_handle = nil
      session.transcribe_confirm_pending = false
      local ctx = {
        origin = origin,
        target = request_target,
        source_history_id = state.last_history_id,
        stage = "transcribe",
        memory = memory_session,
      }
      if memory_session then
        memory_session:set_history_id(ctx.source_history_id)
      end

      -- 详细日志：定位 same_tab 判断问题
      local origin_tab = origin and origin.tabpage or nil
      local current_tab = vim.api.nvim_get_current_tabpage()
      local is_same_tab = origin and origin_tab and origin_tab == current_tab

      debug_log("transcribe", "result_ready_DEBUG", {
        origin_tabpage_from_origin = origin_tab,
        origin_tabpage_var = origin_tabpage,
        same_tab_calc = tostring(is_same_tab),
        origin_winid = origin and origin.winid or "nil",
        current_tabpage = current_tab,
      })

      -- 准备 model info
      local polish_model
      local ok_provider, provider = pcall(require, "s2t.ai.provider")
      local provider_key = ok_provider and provider.get_default_provider() or nil
      if provider_key == "deepseek" and cfg.deepseek and cfg.deepseek.enabled then
        polish_model = string.format("DeepSeek %s", cfg.deepseek.model or "deepseek-v4-pro")
      elseif not provider_key then
        if cfg.deepseek and cfg.deepseek.enabled then
          polish_model = string.format("DeepSeek %s", cfg.deepseek.model or "deepseek-v4-pro")
        end
      end
      local model_info = polish_model and string.format("[polish:%s]", polish_model) or "[polish:unset]"
      local confirm_title = string.format(" Trans (Enter paste | y copy | p polish | q cancel) %s ", model_info)
      local confirm_opts = {
        enter = true,
        model_info = model_info,
        title = confirm_title,
        metadata = metadata,
      }

      if origin and origin_tab and origin_tab == current_tab then
        debug_log("transcribe", "same_tab_show_confirm", {
          origin_tabpage = origin_tab,
          current_tab = current_tab,
        })
      else
        debug_log("transcribe", "save_to_pending", {
          origin_tabpage = origin_tab,
          current_tabpage = current_tab,
        })
      end

      local function show_result(display_text)
        -- 即时候选与 pending 共用同一个确认入口
        open_confirm_entry(ctx, display_text, confirm_opts)
        local current_tab_now = vim.api.nvim_get_current_tabpage()
        if not (origin and origin_tab and vim.api.nvim_tabpage_is_valid(origin_tab)
          and origin_tab == current_tab_now) then
          vim.schedule(function()
            require("s2t.ui.notify").info(
              string.format("Transcription complete (Tab %d), switch to this tab to view", origin_tab or 0)
            )
          end)
          debug_log("transcribe", "pending_saved", {
            pending_tabpage = origin_tab,
            pending_count = vim.tbl_count(pending_confirms),
          })
        end
      end

      if memory_session and memory_mode ~= "off" then
        local opened = false
        session.transcribe_confirm_pending = true
        local caller = memory_caller_context(origin, memory_cfg, session.transcribe_project)
        session.transcribe_memory_caller = caller
        local caller_project_id = caller.project_id
        local correct_project_retry_done = false
        local function send_correct(correct_caller, cb)
          local ok_call, handle = pcall(function()
            local payload = {
              v = 1,
              text = text,
              observe = memory_mode == "observe",
            }
            for key, value in pairs(correct_caller) do
              payload[key] = value
            end
            return require("s2t.memory.client").correct(memory_cfg, payload, cb)
          end)
          if not ok_call then
            cb(false, { code = "cli_unavailable" }, nil)
            return nil
          end
          return handle
        end
        local finish_correct
        finish_correct = function(ok, err, response)
          if opened or not session.transcribe_confirm_pending or session.transcribe_cancelled
            or memory_token ~= session.transcribe_memory_token then
            return
          end
          if not ok and err and err.code == "not_found" and not correct_project_retry_done
            and caller.project_id ~= nil then
            correct_project_retry_done = true
            local context = load_memory_context()
            if context and type(context.set_project_cli_registered) == "function" then
              context.set_project_cli_registered(caller.project_id, false)
            end
            local retry_caller = vim.deepcopy(caller)
            retry_caller.project_id = nil
            retry_caller.project_revision = nil
            retry_caller.project_enabled = false
            session.transcribe_memory_handle = nil
            local retry_handle = send_correct(retry_caller, finish_correct)
            if retry_handle and session.transcribe_confirm_pending and not session.transcribe_cancelled
              and memory_token == session.transcribe_memory_token then
              session.transcribe_memory_handle = retry_handle
            end
            return
          end
          session.transcribe_confirm_pending = false
          session.transcribe_memory_handle = nil
          if not (origin and origin_tab and vim.api.nvim_tabpage_is_valid(origin_tab)) then
            memory_session:discard()
            release_ctx_auth(ctx)
            clear_origin(origin)
            return
          end
          opened = true
          local display_text = text
          if ok and response and response.not_ready ~= true then
            memory_session:on_correct_result(response, memory_mode)
            if type(response.mode) == "string" or type(response.enhancement) == "string" then
              log.info("Memory", "correct result", {
                mode = response.mode,
                enhancement = response.enhancement,
                suggestions = type(response.suggestions) == "table" and #response.suggestions or 0,
                warnings = type(response.warnings) == "table" and #response.warnings or 0,
                interceptions = type(response.interceptions) == "table" and #response.interceptions or 0,
              })
            end
            local context = load_memory_context()
            if context and caller_project_id and type(response.project_revision) == "number" then
              context.set_project_revision(caller_project_id, response.project_revision)
            end
            if memory_cfg.suggestions ~= false and type(response.suggestions) == "table"
              and #response.suggestions > 0 then
              local applied = memory_mode == "active" and type(response.applied) == "table"
                and response.applied or {}
              ctx.suggestions = map_suggestions_to_display(response.suggestions, applied)
              ctx.project_id = caller_project_id
            end
            if memory_cfg.smart_format ~= false then
              ctx.memory_format_fn = function(format_text, cb)
                local ok_client, client = pcall(require, "s2t.memory.client")
                if not ok_client or type(client.format) ~= "function" then
                  cb(false, { code = "cli_unavailable" })
                  return
                end
                client.format(memory_cfg, { text = format_text }, cb)
              end
            end
            if memory_mode == "active" and type(response.text) == "string" then
              display_text = response.text
            end
          else
            memory_session:on_correct_failure()
            if err then
              if err.code == "stale_suggestion" and caller_project_id then
                local context = load_memory_context()
                if context then
                  context.invalidate_project_revision(caller_project_id)
                end
              end
              log.warn("Memory", "correct fallback", { code = err.code or "unknown_error" })
            end
          end
          show_result(display_text)
        end

        local handle = send_correct(caller, finish_correct)
        if handle and session.transcribe_confirm_pending and not session.transcribe_cancelled
          and memory_token == session.transcribe_memory_token then
          session.transcribe_memory_handle = handle
        end
      else
        show_result(text)
      end
    end,
    on_error = function(err)
      discard_session_memory(session)
      session.transcribe_job = nil
      local failed_audio_path = session.transcribe_audio_path
      session.transcribe_audio_path = nil
      close_transcribe_ui(session)

      local cleanup_cfg = require("s2t.config").get()
      if cleanup_cfg.audio and not cleanup_cfg.audio.save_audio_files and failed_audio_path and fs.exists(failed_audio_path) then
        fs.unlink(failed_audio_path)
      end

      if session.transcribe_cancelled then
        release_session_target(session)
        clear_origin(session.transcribe_origin)
        session.transcribe_origin = nil
        return
      end
      release_session_target(session)
      clear_origin(session.transcribe_origin)
      session.transcribe_origin = nil
      debug_log("transcribe", "error", { error = tostring(err) })

      -- 把豆包原始错误码翻译成用户能直接行动的原因
      local friendly = tostring(err)
      local lowered = friendly:lower()
      if lowered:find("no valid speech") or lowered:find("20000003") or lowered:find("silence audio") then
        friendly = "S2T: 转写失败——录音中没有检测到有效语音（音频为静音）。\n"
          .. "请检查麦克风权限与默认输入设备；macOS 下若在 tmux 中运行，"
          .. "需由同一个终端应用启动 tmux server，否则系统会静默拒绝麦克风。"
      end

      require("s2t.ui.notify").error(friendly)
      system_notify.transcription_result(false, { path = path, error = friendly })
    end,
  })
end

function M.polish_interactive(explicit_range)
  local session = get_session()
  if session.deepseek_job or session.transcribe_job or session.recording then
    require("s2t.ui.notify").warn("S2T is busy.")
    return
  end

  local origin = capture_origin()
  local target = nil
  local source_text = nil

  local range = explicit_range or buffer.get_visual_range()
  if range then
    source_text = buffer.get_selection_text(range) or ""
    target = vim.tbl_extend("force", { type = "range" }, range)
    if vim.fn.mode():match("[vV\22]") then
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", true)
    end
    log.trace("Orchestrator", "polish source=visual", { len = #source_text })
  elseif state.last_text and state.last_text ~= "" then
    source_text = state.last_text
    target = { type = "cursor" }
    log.trace("Orchestrator", "polish source=last_transcription", { len = #source_text })
  else
    source_text = buffer.get_current_line()
    target = { type = "line", bufnr = vim.api.nvim_get_current_buf(), row = vim.api.nvim_win_get_cursor(0)[1] - 1 }
    log.trace("Orchestrator", "polish source=line", { len = #source_text })
  end

  if not source_text or source_text == "" then
    clear_origin(origin)
    require("s2t.ui.notify").warn("No text to polish")
    return
  end

  M._polish_vibe(source_text, target, { origin = origin })
end

function M.polish_from_history(_item)
  local session = get_session()
  if session.deepseek_job or session.transcribe_job or session.recording then
    require("s2t.ui.notify").warn("S2T is busy.")
    return
  end
  local origin = capture_origin()
  log.trace("Orchestrator", "polish source=history", { history_id = _item.id, len = _item.text and #_item.text or 0 })
  local text = _item.text or ""
  if text == "" then
    clear_origin(origin)
    require("s2t.ui.notify").warn("No text in history item")
    return
  end
  M._polish_vibe(text, { type = "cursor" }, { source_history_id = _item.id, origin = origin })
end

function M._polish_vibe(text, target, meta)
  meta = meta or {}
  local polish_ctx = meta.confirm_ctx
  local memory_session = meta.memory_session or (polish_ctx and polish_ctx.memory)
  local session = get_session((meta.origin and meta.origin.tabpage) or nil)
  local task = "vibe coding"

  local provider = require("s2t.ai.provider")
  local selected_provider = provider.select_provider_interactive()
  if not selected_provider then
    require("s2t.ui.notify").info("Canceled")
    if polish_ctx then
      open_confirm_entry(polish_ctx, meta.pre_polish_text or text, { enter = true })
      return
    end
    if memory_session then
      memory_session:discard()
    end
    clear_origin(meta.origin)
    return
  end

  provider.set_default_provider(selected_provider)

  local provider_names = {
    deepseek = "DeepSeek",
    agent = "s2t-agent",
  }
  local provider_name = provider_names[selected_provider] or selected_provider

  log.info("Orchestrator", "ai processing start", {
    provider = selected_provider,
    provider_name = provider_name,
    task = task,
    len = #text,
    source_history_id = meta.source_history_id,
  })

  local ok, status = pcall(require, "s2t.ui.nui.status")
  if ok then
    run_in_origin_context(meta.origin, function()
      session.deepseek_ui = status.open({ title = provider_name, status = "Processing…" })
    end)
  else
    require("s2t.ui.notify").info(string.format("%s processing…", provider_name))
  end

  session.deepseek_cancelled = false
  session.deepseek_origin = meta.origin

  local finished = false
  local user_cancelled = false
  local job_ref = nil
  local job_ui = session.deepseek_ui
  local target_key_at_start = polish_ctx and target_change_key(polish_ctx.target, polish_ctx.origin) or nil

  local function close_job_ui()
    if job_ui then
      if job_ui.close then
        pcall(job_ui.close)
      end
      if session.deepseek_ui == job_ui then
        session.deepseek_ui = nil
      end
      job_ui = nil
    end
  end

  local function clear_job_ref()
    if session.deepseek_job == job_ref then
      session.deepseek_job = nil
    end
  end

  local function notify_job_error(err)
    if tostring(err) ~= "agent_busy" then
      require("s2t.ui.notify").error(tostring(err))
    end
  end

  local function on_success_cb(result)
    if finished then
      return
    end
    finished = true
    clear_job_ref()
    close_job_ui()

    if selected_provider == "agent" and polish_ctx
      and target_change_key(polish_ctx.target, polish_ctx.origin) ~= target_key_at_start then
      log.warn("Orchestrator", "agent target changed during polish; kept original text")
      require("s2t.ui.notify").warn("Target changed; kept original text")
      open_confirm_entry(polish_ctx, meta.pre_polish_text or text, { enter = true })
      return
    end

      log.info("Orchestrator", "ai processing success", {
        provider = selected_provider,
        task = task,
        input_len = result.original_text and #result.original_text or nil,
        output_len = result.output_text and #result.output_text or nil,
        model = result.model,
      })

      local polish_diag = require("s2t.core.polish_diagnostics")
      local diag_summary = polish_diag.from_result(result)
      local diag_metadata = polish_diag.to_history_metadata(diag_summary)

      local function record_polish_history(final_text)
        local metadata = {
          model = result.model,
          usage = result.usage,
        }
        if diag_metadata ~= nil then
          metadata.polish_diagnostics = diag_metadata
        end
        local item = history.add({
          text = final_text,
          provider = selected_provider,
          task_type = task,
          source_history_id = meta.source_history_id,
          metadata = metadata,
        })
        state.last_text = final_text
        state.last_history_id = item and item.id or nil
        log.info("Orchestrator", "ai processing applied", {
          provider = selected_provider,
          task = task,
          history_id = state.last_history_id,
          output_len = #final_text,
        })
        return item
      end

      local function finalize_accept(final_text)
        local applied = apply_target(target, final_text, meta.origin)
        clear_origin(meta.origin)
        session.deepseek_origin = nil
        record_polish_history(final_text)
        require("s2t.ui.notify").info("S2T pasted")
        if memory_session then
          if applied then
            finish_memory_session(memory_session, final_text, true)
          else
            memory_session:discard()
          end
        end
      end

      local function finalize_cancel()
        clear_origin(meta.origin)
        session.deepseek_origin = nil
        if memory_session and not polish_ctx then
          memory_session:discard()
        end
        require("s2t.ui.notify").info("Canceled")
      end

      -- 语音确认润色后的结果回到统一确认入口，不直接本地替换
      local function finalize_remote_accept(final_text)
        session.deepseek_origin = nil
        record_polish_history(final_text)
        local origin_tab = polish_ctx.origin and polish_ctx.origin.tabpage
        local pending_after = origin_tab ~= nil
          and vim.api.nvim_tabpage_is_valid(origin_tab)
          and origin_tab ~= vim.api.nvim_get_current_tabpage()
        open_confirm_entry(polish_ctx, final_text, { enter = true })
        if pending_after then
          vim.schedule(function()
            require("s2t.ui.notify").info(string.format(
              "Polished result ready (Tab %d), switch to this tab to view", origin_tab))
          end)
        end
      end

      local function finalize_remote_cancel()
        session.deepseek_origin = nil
        require("s2t.ui.notify").info("Canceled")
        open_confirm_entry(polish_ctx, meta.pre_polish_text or text, { enter = true })
      end

      local ok2, compare = pcall(require, "s2t.ui.nui.compare")
      if ok2 then
        run_in_origin_context(meta.origin, function()
          local enter = true
          if meta.origin and meta.origin.tabpage and vim.api.nvim_tabpage_is_valid(meta.origin.tabpage) then
            enter = meta.origin.tabpage == vim.api.nvim_get_current_tabpage()
          end
          local compare_opts = {
            original_title = " Original ",
            result_title = string.format(" Result - %s (Enter accept, y copy, q cancel) ", provider_name),
            original = result.original_text,
            result = result.output_text,
            enter = enter,
            on_accept = polish_ctx and finalize_remote_accept or finalize_accept,
            on_cancel = polish_ctx and finalize_remote_cancel or finalize_cancel,
            diagnostics = diag_summary,
          }
          if polish_ctx then
            compare_opts.target_label = target_label(polish_ctx.target)
            compare_opts.status_label = "待确认"
          end
          compare.open(compare_opts)
        end)
        return
      end

      local ok_confirm, confirm = pcall(require, "s2t.ui.nui.confirm")
      if ok_confirm then
        if polish_ctx then
          open_confirm_entry(polish_ctx, result.output_text, { enter = true })
          return
        end
        run_in_origin_context(meta.origin, function()
          local enter = true
          if meta.origin and meta.origin.tabpage and vim.api.nvim_tabpage_is_valid(meta.origin.tabpage) then
            enter = meta.origin.tabpage == vim.api.nvim_get_current_tabpage()
          end
          confirm.open({
            title = string.format(" %s (Enter paste, y copy, q cancel) ", provider_name),
            text = result.output_text,
            enter = enter,
            on_accept = finalize_accept,
            on_cancel = finalize_cancel,
          })
        end)
        return
      end

      if polish_ctx then
        buffer.yank_to_register("+", result.output_text)
        if polish_ctx.memory then
          polish_ctx.memory:discard()
        end
        release_ctx_auth(polish_ctx)
        clear_origin(meta.origin)
        session.deepseek_origin = nil
        require("s2t.ui.notify").warn("No confirmation UI; polished result copied to clipboard and not sent")
        return
      end

      vim.ui.select({ "Paste", "Copy", "Cancel" }, { prompt = string.format("%s result> ", provider_name) }, function(choice2)
        if choice2 == "Paste" then
          finalize_accept(result.output_text)
          return
        end

        if choice2 == "Copy" then
          buffer.yank_to_register("+", result.output_text)
          if memory_session then
            memory_session:discard()
          end
          clear_origin(meta.origin)
          session.deepseek_origin = nil
          require("s2t.ui.notify").info("Copied to clipboard")
          return
        end

        finalize_cancel()
      end)
  end

  local function on_error_cb(err)
    if finished then
      return
    end
    finished = true
    clear_job_ref()
    close_job_ui()
    local was_cancelled = user_cancelled
      or (session.deepseek_cancelled and session.deepseek_job == nil)
    if was_cancelled then
        session.deepseek_cancelled = false
        if polish_ctx then
          session.deepseek_origin = nil
          open_confirm_entry(polish_ctx, meta.pre_polish_text or text, { enter = true })
          return
        end
        if memory_session then
          memory_session:discard()
        end
        clear_origin(meta.origin)
        session.deepseek_origin = nil
        return
      end
      if polish_ctx then
        session.deepseek_origin = nil
        log.error("Orchestrator", "ai processing error", { provider = selected_provider, error = tostring(err) })
        notify_job_error(err)
        open_confirm_entry(polish_ctx, meta.pre_polish_text or text, { enter = true })
        return
      end
      if memory_session then
        memory_session:discard()
      end
      clear_origin(meta.origin)
      session.deepseek_origin = nil
      log.error("Orchestrator", "ai processing error", { provider = selected_provider, error = tostring(err) })
      notify_job_error(err)
  end

  local ok_call, proc_ret = pcall(provider.process_text, text, selected_provider, {
    task = task,
    on_success = function(result)
      on_success_cb(result)
    end,
    on_error = function(err)
      on_error_cb(err)
    end,
    on_progress = function(progress)
      if finished or session.deepseek_cancelled or selected_provider ~= "agent" then
        return
      end
      if session.deepseek_ui ~= job_ui or not job_ui or type(progress) ~= "table" then
        return
      end
      if progress.stage == "searching" then
        job_ui.set_status("Searching…")
      end
    end,
    agent_window_key = meta.agent_window_key,
    agent_target_id = meta.agent_target_id,
    agent_entry = meta.agent_entry or (polish_ctx and "confirm_remote" or "confirm_local"),
    agent_memory = meta.agent_snapshot,
    agent_bufnr = (meta.origin and meta.origin.bufnr)
      or (polish_ctx and polish_ctx.origin and polish_ctx.origin.bufnr),
  })

  if not ok_call then
    on_error_cb(proc_ret)
    return
  end

  local raw_job = proc_ret
  job_ref = {
    cancel = function(signal)
      user_cancelled = true
      if raw_job and raw_job.cancel then
        return raw_job.cancel(signal)
      end
    end,
  }
  if not finished then
    session.deepseek_job = job_ref
  end
end

function M.cancel()
  local session = get_session()
  log.debug("Orchestrator", "cancel requested", {
    has_recording = session.recording ~= nil,
    has_transcribe_job = session.transcribe_job ~= nil,
    has_deepseek_job = session.deepseek_job ~= nil,
  })

  if session.recording then
    M.cancel_recording()
    return
  end

  if session.transcribe_confirm_pending then
    session.transcribe_cancelled = true
    session.transcribe_memory_token = (session.transcribe_memory_token or 0) + 1
    discard_session_memory(session)
    release_session_target(session)
    clear_origin(session.transcribe_origin)
    session.transcribe_origin = nil
    require("s2t.ui.notify").warn("S2T canceled")
    return
  end

  if session.transcribe_job then
    local transcribe_audio_path = session.transcribe_audio_path
    session.transcribe_audio_path = nil
    session.transcribe_cancelled = true
    session.transcribe_memory_token = (session.transcribe_memory_token or 0) + 1
    discard_session_memory(session)
    session.transcribe_job.cancel("sigterm")
    session.transcribe_job = nil
    close_transcribe_ui(session)
    release_session_target(session)
    local cfg = require("s2t.config").get()
    if cfg.audio and not cfg.audio.save_audio_files and transcribe_audio_path and fs.exists(transcribe_audio_path) then
      fs.unlink(transcribe_audio_path)
    end
    clear_origin(session.transcribe_origin)
    session.transcribe_origin = nil
    require("s2t.ui.notify").warn("S2T canceled")
    return
  end

  if session.deepseek_job then
    session.deepseek_cancelled = true
    session.deepseek_job.cancel("sigterm")
    session.deepseek_job = nil
    close_deepseek_ui(session)
    clear_origin(session.deepseek_origin)
    session.deepseek_origin = nil
    require("s2t.ui.notify").warn("S2T canceled")
    return
  end

  require("s2t.ui.notify").info("Nothing to cancel")
end

-- 返回本实例所有 session 正在使用的音频文件路径集合（供巡检跳过）
function M.active_audio_paths()
  local paths = {}
  for _, session in iter_sessions() do
    if session.recording and session.recording.path then
      paths[session.recording.path] = true
    end
    if session.transcribe_audio_path then
      paths[session.transcribe_audio_path] = true
    end
  end
  return paths
end

-- Neovim 退出时调用：终止所有 session 的录音/转写/润色任务，
-- 防止 uv.spawn 的子进程（尤其是 sox）在 Neovim 退出后孤儿化继续运行
function M.shutdown()
  local cfg = require("s2t.config").get()
  for _, session in iter_sessions() do
    if session.recording then
      local rec = session.recording
      session.recording = nil
      recorder.stop(rec)
      if cfg.audio and not cfg.audio.save_audio_files and rec.path then
        fs.unlink(rec.path)
      end
    end
    if session.recording_timer then
      stop_timer(session.recording_timer)
      session.recording_timer = nil
    end
    if session.transcribe_job then
      session.transcribe_cancelled = true
      session.transcribe_job.cancel("sigterm")
      session.transcribe_job = nil
      release_session_target(session)
      if cfg.audio and not cfg.audio.save_audio_files and session.transcribe_audio_path then
        fs.unlink(session.transcribe_audio_path)
        session.transcribe_audio_path = nil
      end
    end
    if session.deepseek_job then
      session.deepseek_cancelled = true
      session.deepseek_job.cancel("sigterm")
      session.deepseek_job = nil
    end
    discard_session_memory(session)
  end
  for _, pending in pairs(pending_confirms) do
    local ctx = pending.target_ctx
    if ctx and ctx.memory then
      pcall(function()
        ctx.memory:discard()
      end)
    end
  end
end

-- 显示指定 tabpage 的待确认弹窗
function M.show_confirm_for_tabpage(tabpage)
  local pending = pending_confirms[tabpage]
  if not pending then
    debug_log("pending", "no_pending_for_tabpage", { tabpage = tabpage })
    return false
  end

  debug_log("pending", "show_for_tabpage", {
    tabpage = tabpage,
    text_len = #pending.text,
    model_info = pending.model_info,
  })

  local origin = pending.origin
  local ctx = pending.target_ctx or {
    origin = origin,
    target = pending.target,
    source_history_id = pending.source_history_id,
    stage = "transcribe",
  }

  -- 清除 pending 后通过统一入口展示
  pending_confirms[tabpage] = nil
  local opts = {
    enter = true,
    model_info = pending.model_info,
    title = pending.title,
    metadata = pending.metadata,
  }
  local confirm_ui = open_confirm_entry(ctx, pending.text, opts)
  debug_log("pending", "shown_and_cleared", { tabpage = tabpage, shown = confirm_ui ~= nil })
  return confirm_ui ~= nil
end

-- 清理已关闭标签页对应的待确认结果与授权
function M.prune_closed_tabs()
  for tabpage, pending in pairs(pending_confirms) do
    if type(tabpage) ~= "number" or not vim.api.nvim_tabpage_is_valid(tabpage) then
      pending_confirms[tabpage] = nil
      local ctx = pending.target_ctx
      if ctx then
        if ctx.memory then
          pcall(function()
            ctx.memory:discard()
          end)
        end
        release_ctx_auth(ctx)
      end
      clear_origin(pending.origin)
      pcall(function()
        require("s2t.output.dispatch").revoke_tab(tabpage)
      end)
    end
  end
end

function M.show_pending_confirm(session)
  -- Check if there are active popups in other tabpages
  -- If yes, return true to indicate pending confirm is needed

  local current_tabpage = vim.api.nvim_get_current_tabpage()
  debug_log("pending", "check_active", {
    from_tabpage = current_tabpage,
    session_tab = "dynamic",
  })

  for tabpage, sess in iter_sessions() do
    if tabpage ~= current_tabpage then
      -- Check if other tabpage has active popups
      -- Also check if the popup window is still valid
      local has_recording = (sess.recording and sess.recording ~= nil)
      local has_recording_ui = (sess.recording_ui and sess.recording_ui.close and
        sess.recording_ui.winid and vim.api.nvim_win_is_valid(sess.recording_ui.winid))
      local has_transcribe_job = (sess.transcribe_job and sess.transcribe_job ~= nil)
      local has_transcribe_ui = (sess.transcribe_ui and sess.transcribe_ui.close and
        sess.transcribe_ui.winid and vim.api.nvim_win_is_valid(sess.transcribe_ui.winid))
      local has_deepseek_job = (sess.deepseek_job and sess.deepseek_job ~= nil)
      local has_deepseek_ui = (sess.deepseek_ui and sess.deepseek_ui.close and
        sess.deepseek_ui.winid and vim.api.nvim_win_is_valid(sess.deepseek_ui.winid))

      debug_log("pending", "check_tabpage", {
        tabpage = tabpage,
        recording = has_recording,
        recording_ui = has_recording_ui,
        transcribe_job = has_transcribe_job,
        transcribe_ui = has_transcribe_ui,
        deepseek_job = has_deepseek_job,
        deepseek_ui = has_deepseek_ui,
      })

      if has_recording or has_recording_ui or has_transcribe_job or has_transcribe_ui or has_deepseek_job or has_deepseek_ui then
        -- Found active popups in other tabpage, return true
        debug_log("pending", "found_active", { tabpage = tabpage })
        return true
      end
    end
  end

  -- No active popups found in other tabpages, return false
  debug_log("pending", "no_active_found", {})
  return false
end

return M
