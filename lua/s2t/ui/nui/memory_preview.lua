---Manual-edit rule preview/save window (U3).
---Presents candidate word pairs, cycles match modes with async CLI
---previews, and writes long-term rules only after an explicit save.
local notify = require("s2t.ui.notify")

local M = {}

local MODES = { "exact", "case_insensitive", "normalized" }
local MODE_LABELS = {
  exact = "精确",
  case_insensitive = "忽略大小写",
  normalized = "规范化",
}

local UNKNOWN_CODES = {
  timeout = true,
  cancelled = true,
  cli_unavailable = true,
  cli_failed = true,
  invalid_response = true,
  version_mismatch = true,
}

local function classify(ok, err, res)
  if ok then
    return { status = "success", rule = res and res.rule or nil, res = res }
  end
  local code = tostring(err and err.code or "unknown_error")
  if code == "conflict" then
    return { status = "conflict", code = code, err = err }
  end
  if UNKNOWN_CODES[code] then
    return { status = "unknown", code = code, err = err }
  end
  return { status = "failure", code = code, err = err }
end

local function truncate_display(text, max_width)
  if max_width <= 0 then
    return ""
  end
  if vim.fn.strdisplaywidth(text) <= max_width then
    return text
  end
  if max_width <= 1 then
    return "…"
  end
  local out = {}
  local width = 0
  local chars = vim.fn.strchars(text)
  for i = 0, chars - 1 do
    local ch = vim.fn.strcharpart(text, i, 1)
    local cw = vim.fn.strdisplaywidth(ch)
    if width + cw > max_width - 1 then
      break
    end
    out[#out + 1] = ch
    width = width + cw
  end
  return table.concat(out) .. "…"
end

local function cycle_mode(current)
  for index, mode in ipairs(MODES) do
    if mode == current then
      return MODES[(index % #MODES) + 1]
    end
  end
  return MODES[1]
end

local Preview = {}
Preview.__index = Preview

function M.open(opts)
  opts = opts or {}
  local cfg = opts.cfg or (function()
    local ok, config = pcall(require, "s2t.config")
    if ok and type(config) == "table" and type(config.get) == "function" then
      local full = config.get()
      return type(full) == "table" and type(full.memory) == "table" and full.memory or {}
    end
    return {}
  end)()
  local client = opts.client or require("s2t.memory.client")
  local candidates = {}
  for _, item in ipairs(type(opts.candidates) == "table" and opts.candidates or {}) do
    if type(item) == "table" and type(item.source) == "string" and item.source ~= ""
      and type(item.target) == "string" and item.target ~= "" then
        candidates[#candidates + 1] = vim.deepcopy(item)
    end
  end
  if #candidates == 0 then
    notify.info("暂无可保存规则的手改")
    return nil
  end

  local self = setmetatable({
    opts = opts,
    cfg = cfg,
    client = client,
    candidates = candidates,
    index = 1,
    modes = {},
    existing = {},
    preview = nil,
    preview_seq = 0,
    loading = true,
    saving = false,
    status_line = nil,
    error_line = nil,
    need_conflict_confirm = false,
    closed = false,
    winid = nil,
    bufnr = nil,
    prev_win = vim.api.nvim_get_current_win(),
    lines = {},
    save_outcome = nil,
  }, Preview)
  self:_init_modes()
  self:_open_window()
  self:_load_existing(function()
    if self.closed then
      return
    end
    self:_load_preview()
  end)
  return self
end

function Preview:_init_modes()
  for i, candidate in ipairs(self.candidates) do
    local rule = self.opts.rule
    if i > 1 then
      rule = nil
    end
    local existing = rule or (type(self.opts.existing_rules) == "table"
      and self.opts.existing_rules[i] or nil)
    if existing then
      self.existing[i] = existing
      self.modes[i] = existing.match_mode or "exact"
    else
      self.modes[i] = "exact"
    end
  end
end

function Preview:_load_existing(done)
  -- No pre-supplied rules: look for pending rules with the same word pair.
  if type(self.opts.existing_rules) == "table" or self.opts.rule then
    done()
    return
  end
  local handle = self.client.memory(self.cfg, { "review" }, function(ok, _, res)
    if self.closed then
      return
    end
    if ok and type(res) == "table" and type(res.rules) == "table" then
      for i, candidate in ipairs(self.candidates) do
        if not self.existing[i] then
          for _, rule in ipairs(res.rules) do
            if rule.state == "pending" and rule.source == candidate.source
              and rule.target == candidate.target then
                self.existing[i] = {
                  id = rule.id,
                  revision = rule.revision,
                  source = rule.source,
                  target = rule.target,
                  state = rule.state,
                  match_mode = rule.match_mode,
                }
                self.modes[i] = rule.match_mode or "exact"
                break
            end
          end
        end
      end
    end
    done()
  end)
  self._existing_handle = handle
end

function Preview:_current_candidate()
  return self.candidates[self.index]
end

function Preview:_current_mode()
  return self.modes[self.index] or "exact"
end

function Preview:_current_existing()
  return self.existing[self.index]
end

function Preview:_open_window()
  if self.winid and vim.api.nvim_win_is_valid(self.winid) then
    return
  end
  local width = math.min(84, math.max(24, vim.o.columns - 4))
  local height = math.min(12, math.max(4, vim.o.lines - 4))
  local row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1)
  local col = math.max(0, math.floor((vim.o.columns - width) / 2))
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buf })
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = buf })
  vim.api.nvim_set_option_value("modifiable", false, { buf = buf })
  vim.api.nvim_set_option_value("swapfile", false, { buf = buf })
  local ok, win = pcall(vim.api.nvim_open_win, buf, self.opts.enter ~= false, {
    relative = "editor",
    row = row,
    col = col,
    width = width,
    height = height,
    style = "minimal",
    border = "rounded",
    title = " 规则预览 ",
    title_pos = "center",
    focusable = true,
    zindex = 70,
  })
  if not ok then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    self.closed = true
    return
  end
  self.winid = win
  self.bufnr = buf
  self.width = width
  self.height = height
  pcall(function() vim.w[win].s2t_owned_child = true end)
  vim.api.nvim_set_option_value("wrap", false, { win = win })
  vim.api.nvim_set_option_value("winblend", 5, { win = win })
  self:_install_keymaps()
  self:_render()
end

function Preview:_install_keymaps()
  local buf = self.bufnr
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local function noop()
    notify.info("请在规则预览中按 m 换模式、s 保存、Esc 返回")
  end
  vim.keymap.set("n", "<Esc>", function() self:close() end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "q", function() self:close() end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "m", function() self:cycle_mode() end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "s", function() self:save() end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "j", function() self:switch_candidate(1) end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "k", function() self:switch_candidate(-1) end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "g", noop, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set({ "n", "i" }, "<C-s>", noop, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "<CR>", noop, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "?", function()
    notify.info("m 换模式  j/k 切换候选  s 保存长期规则  Esc 返回")
  end, { buffer = buf, nowait = true, silent = true })
end

function Preview:_build_lines()
  local candidate = self:_current_candidate()
  local existing = self:_current_existing()
  local mode = self:_current_mode()
  local preview = self.preview
  local inner = self.width - 2
  local lines = {}
  local function add(text)
    lines[#lines + 1] = truncate_display(text, inner)
  end
  local saved_marker = candidate.saved and "  已保存" or ""
  add(string.format("手改 %d/%d    %s → %s%s", self.index, #self.candidates,
    candidate.source, candidate.target, saved_marker))
  local mode_parts = {}
  for _, item in ipairs(MODES) do
    if item == mode then
      mode_parts[#mode_parts + 1] = "[" .. MODE_LABELS[item] .. "]"
    else
      mode_parts[#mode_parts + 1] = MODE_LABELS[item]
    end
  end
  add("匹配        " .. table.concat(mode_parts, "   "))
  local function list_text(items)
    if type(items) ~= "table" or #items == 0 then
      return "—"
    end
    return table.concat(items, "  ")
  end
  if preview then
    add("会替换      " .. list_text(preview.coverage_examples))
    add("未覆盖      " .. list_text(preview.not_covered_examples))
    local risk_parts = {}
    local conflicts = type(preview.conflicts) == "table" and preview.conflicts or {}
    if #conflicts == 0 then
      risk_parts[#risk_parts + 1] = "无已知冲突"
    else
      risk_parts[#risk_parts + 1] = string.format("存在冲突 %d 项", #conflicts)
      for _, item in ipairs(conflicts) do
        risk_parts[#risk_parts + 1] = string.format("%s→%s[%s]", tostring(item.source),
          tostring(item.target), tostring(item.state))
      end
    end
    if preview.recommendation_risk and preview.recommendation_risk ~= "" then
      risk_parts[#risk_parts + 1] = "风险:" .. tostring(preview.recommendation_risk)
    end
    if preview.recommended_match_mode and preview.recommended_match_mode ~= mode then
      risk_parts[#risk_parts + 1] = "推荐:" .. MODE_LABELS[preview.recommended_match_mode]
    end
    add("风险        " .. table.concat(risk_parts, "  "))
    local sample_label = preview.simulated and "示例文本" or "样本文本"
    add(string.format("样本        %s", sample_label))
  elseif self.loading then
    add("会替换      （预览中…）")
    add("未覆盖      ")
    add("风险        ")
  else
    add("会替换      ")
    add("未覆盖      ")
    add("风险        ")
  end
  if preview and preview.preview_required and preview.preview_token then
    add("预览令牌    已绑定（模式切换后重新生成）")
  end
  if self.error_line and self.error_line ~= "" then
    add("状态        " .. self.error_line)
  elseif self.saving then
    add("状态        正在保存…（可继续发送，学习将等待结果）")
  elseif self.loading then
    add("状态        正在加载预览…（保存已禁用）")
  elseif self.status_line and self.status_line ~= "" then
    add("状态        " .. self.status_line)
  else
    add("状态        明确保存后才写入长期规则；Esc 返回")
  end
  add("m 换模式   j/k 换候选   s 保存长期规则   Esc 返回")
  return lines
end

function Preview:_render()
  if self.closed then
    return
  end
  if not (self.bufnr and vim.api.nvim_buf_is_valid(self.bufnr)) then
    return
  end
  local lines = self:_build_lines()
  self.lines = lines
  vim.api.nvim_set_option_value("modifiable", true, { buf = self.bufnr })
  vim.api.nvim_buf_set_lines(self.bufnr, 0, -1, false, lines)
  vim.api.nvim_set_option_value("modifiable", false, { buf = self.bufnr })
  if self.winid and vim.api.nvim_win_is_valid(self.winid) then
    local height = math.max(4, math.min(16, #lines, math.max(4, vim.o.lines - 4)))
    local width = self.width
    pcall(vim.api.nvim_win_set_config, self.winid, {
      relative = "editor",
      row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
      col = math.max(0, math.floor((vim.o.columns - width) / 2)),
      width = width,
      height = height,
    })
  end
end

function Preview:_load_preview()
  if self.closed then
    return
  end
  self.preview_seq = self.preview_seq + 1
  local seq = self.preview_seq
  self.loading = true
  self.saving = false
  self.preview = nil
  self.error_line = nil
  self.need_conflict_confirm = false
  self:_render()
  local candidate = self:_current_candidate()
  local mode = self:_current_mode()
  local existing = self:_current_existing()
  local argv = {
    "preview",
    "--source", candidate.source,
    "--target", candidate.target,
    "--match-mode", mode,
  }
  if existing and type(existing.id) == "string" then
    table.insert(argv, "--rule-id")
    table.insert(argv, existing.id)
  end
  local sample = self.opts.sample_text
  if type(sample) == "string" and sample ~= "" and #sample <= 16384 then
    table.insert(argv, "--text")
    table.insert(argv, sample)
  end
  self.client.memory(self.cfg, argv, function(ok, err, res)
    if self.closed or seq ~= self.preview_seq then
      return
    end
    self.loading = false
    if not ok or type(res) ~= "table" or type(res.preview) ~= "table" then
      self.preview = nil
      self.error_line = "预览失败：" .. tostring(err and err.code or "invalid_response")
      self:_render()
      return
    end
    local preview = res.preview
    if self.opts.db_generation and preview.db_generation
      and preview.db_generation ~= self.opts.db_generation then
      self.preview = nil
      self.error_line = "库代次已变化，保存已禁用"
      self:_render()
      return
    end
    self.preview = preview
    self.error_line = nil
    self.status_line = nil
    if type(preview.conflicts) == "table" and #preview.conflicts > 0 then
      self.status_line = "存在冲突：保存时将再次确认"
    end
    self:_render()
  end)
end

function Preview:cycle_mode()
  if self.closed or self.saving then
    return false
  end
  self.modes[self.index] = cycle_mode(self:_current_mode())
  self:_load_preview()
  return true
end

function Preview:switch_candidate(delta)
  if self.closed or self.saving or #self.candidates <= 1 then
    return false
  end
  local next_index = self.index + (delta or 1)
  if next_index < 1 then
    next_index = #self.candidates
  elseif next_index > #self.candidates then
    next_index = 1
  end
  if next_index == self.index then
    return false
  end
  self.index = next_index
  self.status_line = nil
  self:_load_preview()
  return true
end

function Preview:_conflict_lines()
  local preview = self.preview
  local lines = {}
  if type(preview) == "table" and type(preview.conflicts) == "table" then
    for _, item in ipairs(preview.conflicts) do
      lines[#lines + 1] = string.format("%s → %s (%s, rev %s)",
        tostring(item.source), tostring(item.target), tostring(item.state), tostring(item.revision))
    end
  end
  if #lines == 0 then
    lines[#lines + 1] = "（无冲突详情）"
  end
  return lines
end

function Preview:_build_request(confirm_conflict)
  local candidate = self:_current_candidate()
  local preview = self.preview
  local existing = self:_current_existing()
  local mode = self:_current_mode()
  local request = {
    v = 1,
    db_generation = preview and preview.db_generation or self.opts.db_generation,
    source = candidate.source,
    target = candidate.target,
    match_mode = mode,
  }
  if existing then
    request.action = "approve"
    request.rule_id = existing.id
    request.expected_revision = existing.revision
    request.expected_source = existing.source or candidate.source
    request.expected_target = existing.target or candidate.target
  else
    request.action = "add"
    request.state = "active"
  end
  if preview and type(preview.preview_token) == "string" and preview.preview_token ~= "" then
    request.preview_token = preview.preview_token
  end
  if confirm_conflict then
    request.confirm_conflict = true
  end
  return request
end

function Preview:_perform_save(confirm_conflict)
  if self.closed then
    return
  end
  if self.loading then
    notify.info("预览尚未完成，暂不能保存")
    return
  end
  if self.saving then
    notify.info("正在保存，请勿重复提交")
    return
  end
  if not self.preview then
    notify.warn("预览不可用，无法保存：" .. tostring(self.error_line or "unknown"))
    return
  end
  if self.preview.preview_required and (type(self.preview.preview_token) ~= "string"
    or self.preview.preview_token == "") then
    notify.warn("需要有效的预览令牌，请重新预览")
    return
  end
  self.saving = true
  self.error_line = nil
  self.status_line = "正在保存…"
  self:_render()
  local candidate = self:_current_candidate()
  local request = self:_build_request(confirm_conflict)
  local seq = self.preview_seq
  local handled = false
  local function on_outcome(outcome)
    if handled then
      return
    end
    handled = true
    if self.closed then
      return
    end
    self.saving = false
    if seq ~= self.preview_seq then
      -- User changed candidate/mode while the request was in flight; the
      -- request result is still reported to the caller but must not update
      -- the old UI preview.
      return
    end
    outcome = type(outcome) == "table" and outcome or { status = "unknown", code = "unknown_error" }
    self.save_outcome = outcome
    if outcome.status == "success" then
      candidate.saved = true
      self.status_line = "已保存长期规则（立即生效，取消本次发送不会撤销）"
      if type(self.opts.on_saved) == "function" then
        pcall(self.opts.on_saved, candidate, outcome.rule, request)
      end
      notify.info("已保存长期规则（立即生效，取消本次发送不会撤销）")
      self:close()
      return
    end
    if outcome.status == "conflict" then
      self.need_conflict_confirm = true
      self.status_line = "存在冲突：请确认后将停用/替代相关规则"
      self:_load_preview_keep_conflict()
      notify.warn("保存遇到冲突，请查看冲突后再次按 s 确认")
      return
    end
    if outcome.status == "unknown" then
      self.status_line = "写入结果未知：" .. tostring(outcome.code or "unknown")
      self.error_line = "结果未知，请到记忆管理复核；本次不自动重试"
      self:_render()
      notify.warn("规则写入结果未知（" .. tostring(outcome.code or "unknown")
        .. "），请到记忆管理复核；本次不自动重试")
      return
    end
    local code = tostring(outcome.code or "unknown_error")
    self.error_line = "保存失败：" .. code
    self.status_line = nil
    if code == "conflict" then
      self.need_conflict_confirm = true
    elseif code == "preview_required" or code == "stale_generation" or code == "stale_suggestion"
      or code == "revision_mismatch" or code == "duplicate" or code == "suppressed" then
      self.status_line = "状态已刷新，请重新确认后保存"
      self:_refresh_after_conflict()
    else
      self:_render()
    end
    notify.warn("保存长期规则失败：" .. code)
  end
  if type(self.opts.save_fn) == "function" then
    local ok_call, err_call = pcall(self.opts.save_fn, candidate, request, on_outcome, self)
    if not ok_call then
      on_outcome({ status = "unknown", code = "save_callback_error", message = tostring(err_call) })
    end
  else
    self.client.confirm(self.cfg, request, function(ok, err, res)
      on_outcome(classify(ok, err, res))
    end)
  end
end

function Preview:_load_preview_keep_conflict()
  -- Refresh preview/token after a conflict while preserving the pending
  -- explicit-confirmation state.
  local was_conflict = self.need_conflict_confirm
  self:_load_preview()
  self.need_conflict_confirm = was_conflict
  self:_render()
end

function Preview:_refresh_after_conflict()
  self.need_conflict_confirm = false
  self.existing = {}
  self:_load_existing(function()
    if self.closed then
      return
    end
    local existing = self.existing[self.index]
    if existing and existing.match_mode then
      self.modes[self.index] = existing.match_mode
    end
    self:_load_preview()
    self.need_conflict_confirm = false
    self:_render()
  end)
  self:_render()
end

function Preview:save()
  if self.closed then
    return
  end
  if self.loading or self.saving then
    notify.info(self.loading and "预览尚未完成，暂不能保存" or "正在保存，请勿重复提交")
    return
  end
  if self.need_conflict_confirm then
    local lines = self:_conflict_lines()
    table.insert(lines, 1, "保存将替代/停用以下相关规则（立即生效，取消本次发送不会撤销）：")
    vim.ui.select({ "取消", "确认冲突并保存" }, {
      prompt = table.concat(lines, " | "),
    }, function(choice)
      if self.closed or choice ~= "确认冲突并保存" then
        return
      end
      self.need_conflict_confirm = false
      self:_perform_save(true)
    end)
    return
  end
  self:_perform_save(false)
end

function Preview:close()
  if self.closed then
    return
  end
  self.closed = true
  self.preview_seq = self.preview_seq + 1
  if self._existing_handle and self._existing_handle.cancel then
    pcall(self._existing_handle.cancel)
  end
  if self.winid and vim.api.nvim_win_is_valid(self.winid) then
    pcall(vim.api.nvim_win_close, self.winid, true)
  end
  if self.bufnr and vim.api.nvim_buf_is_valid(self.bufnr) then
    pcall(vim.api.nvim_buf_delete, self.bufnr, { force = true })
  end
  self.winid = nil
  self.bufnr = nil
  if self.prev_win and vim.api.nvim_win_is_valid(self.prev_win) then
    pcall(vim.api.nvim_set_current_win, self.prev_win)
  end
  if type(self.opts.on_close) == "function" then
    pcall(self.opts.on_close)
  end
end

function Preview:is_alive()
  return not self.closed and self.winid ~= nil and vim.api.nvim_win_is_valid(self.winid)
end

function Preview:get_state()
  return {
    index = self.index,
    total = #self.candidates,
    command_mode = self:_current_mode(),
    loading = self.loading,
    saving = self.saving,
    preview = vim.deepcopy(self.preview),
    existing = vim.deepcopy(self:_current_existing()),
    need_conflict_confirm = self.need_conflict_confirm,
    status_line = self.status_line,
    error_line = self.error_line,
    closed = self.closed,
    save_outcome = vim.deepcopy(self.save_outcome),
  }
end

function Preview:get_lines()
  return vim.deepcopy(self.lines or {})
end

function Preview:get_current_candidate()
  return vim.deepcopy(self:_current_candidate())
end

M.classify = classify
M.MODES = MODES

return M
