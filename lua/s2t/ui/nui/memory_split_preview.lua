---Per-rule ASR split expansion / restore preview and confirmation window.
---Always previews first, never forces conflicts, and applies only with a fresh
---preview_token bound to the displayed generation and expected revision.
local notify = require("s2t.ui.notify")

local M = {}

local UNKNOWN_CODES = {
  timeout = true,
  cancelled = true,
  cli_unavailable = true,
  cli_failed = true,
  invalid_response = true,
  version_mismatch = true,
}

local STALE_CODES = {
  preview_required = true,
  stale_generation = true,
  stale_suggestion = true,
  revision_mismatch = true,
  conflict = true,
  duplicate = true,
  suppressed = true,
  invalid_rule = true,
  not_found = true,
}

local function truncate_display(text, max_width)
  text = tostring(text or ""):gsub("[\r\n]", " ")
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

local function normalize_candidate(item)
  if type(item) ~= "table" then
    return nil
  end
  if type(item.restore) == "table" then
    local ok_client, client = pcall(require, "s2t.memory.client")
    if ok_client and type(client.valid_split_descriptor) == "function"
      and not client.valid_split_descriptor(item.restore) then
      return nil
    end
    return {
      restore = vim.deepcopy(item.restore),
      rule_id = item.restore.rule_id,
      source = item.restore.source,
      target = item.restore.target,
      reason = item.reason,
    }
  end
  if type(item.rule_id) == "string" and item.rule_id ~= "" then
    return vim.deepcopy(item)
  end
  return nil
end

local SplitPreview = {}
SplitPreview.__index = SplitPreview

function M.open(opts)
  opts = opts or {}
  local cfg = opts.cfg
  if not cfg then
    local ok, config = pcall(require, "s2t.config")
    local full = ok and config.get() or {}
    cfg = type(full) == "table" and type(full.memory) == "table" and full.memory or {}
  end
  local ok_client, default_client = pcall(require, "s2t.memory.client")
  local client = opts.client or (ok_client and default_client or nil)
  if not client then
    notify.warn("记忆客户端不可用")
    return nil
  end
  local candidates = {}
  local raw = opts.candidates
  if type(raw) ~= "table" then
    raw = { { rule_id = opts.rule_id, restore = opts.restore } }
  end
  for _, item in ipairs(raw) do
    local normalized = normalize_candidate(item)
    if normalized then
      candidates[#candidates + 1] = normalized
    end
  end
  if #candidates == 0 then
    notify.info("没有可预览的拆分规则或反向描述")
    return nil
  end

  local self = setmetatable({
    opts = opts,
    cfg = cfg,
    client = client,
    candidates = candidates,
    index = 1,
    preview = nil,
    preview_seq = 0,
    loading = true,
    saving = false,
    status_line = nil,
    error_line = nil,
    closed = false,
    winid = nil,
    bufnr = nil,
    prev_win = vim.api.nvim_get_current_win(),
    lines = {},
    save_outcome = nil,
  }, SplitPreview)
  self:_open_window()
  if self.closed then
    return nil
  end
  self:_load_preview()
  return self
end

function SplitPreview:_current_candidate()
  return self.candidates[self.index]
end

function SplitPreview:_open_window()
  local width = math.min(88, math.max(30, vim.o.columns - 4))
  local height = math.min(14, math.max(8, vim.o.lines - 4))
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buf })
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = buf })
  vim.api.nvim_set_option_value("modifiable", false, { buf = buf })
  vim.api.nvim_set_option_value("swapfile", false, { buf = buf })
  local ok, win = pcall(vim.api.nvim_open_win, buf, self.opts.enter ~= false, {
    relative = "editor",
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    width = width,
    height = height,
    style = "minimal",
    border = "rounded",
    title = " 首字母拆分确认 ",
    title_pos = "center",
    focusable = true,
    zindex = 72,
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
end

function SplitPreview:_install_keymaps()
  local buf = self.bufnr
  local function noop()
    notify.info("按 s 在预览可用且适用时确认写入；q/Esc 取消（零写入）")
  end
  vim.keymap.set("n", "<Esc>", function() self:close() end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "q", function() self:close() end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "s", function() self:save() end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "j", function() self:switch_candidate(1) end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "k", function() self:switch_candidate(-1) end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "m", function()
    notify.info("拆分扩展固定使用 normalized 模式（恢复使用原模式），无需切换")
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "g", noop, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set({ "n", "i" }, "<C-s>", noop, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "<CR>", noop, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "?", function()
    notify.info("j/k 切换候选  s 确认拆分变更  q/Esc 放弃（不写库）  m 模式说明")
  end, { buffer = buf, nowait = true, silent = true })
end

local function list_text(items)
  if type(items) ~= "table" or #items == 0 then
    return "—"
  end
  return table.concat(items, "  ")
end

function SplitPreview:_build_lines()
  local candidate = self:_current_candidate()
  local preview = self.preview
  local inner = (self.width or 84) - 2
  local lines = {}
  local function add(text)
    lines[#lines + 1] = truncate_display(text, inner)
  end
  local is_restore = candidate.restore ~= nil or (preview and preview.operation == "restore")
  local kind_label = is_restore and "拆分恢复" or "拆分扩展"
  local saved_marker = candidate.saved and "  已完成" or ""
  local rule_label = preview and preview.rule_id or candidate.rule_id or "—"
  add(string.format("%s %d/%d  规则=%s%s", kind_label, self.index, #self.candidates,
    rule_label, saved_marker))
  if preview then
    local base = preview.baseline_rule or {}
    local prop = preview.proposed_rule or {}
    add(string.format("当前规则    %s (%s) → %s  rev=%s",
      tostring(base.source), tostring(base.match_mode), tostring(base.target),
      tostring(preview.expected_revision)))
    local preserved = preview.old_form_preserved and base.source ~= prop.source
      and "（原连写仍保留）" or ""
    add(string.format("拟改为      %s (%s) → %s%s",
      tostring(prop.source), tostring(prop.match_mode), tostring(prop.target), preserved))
    add("会替换      " .. list_text(preview.coverage_examples))
    add("未覆盖      " .. list_text(preview.not_covered_examples))
    local blockers = type(preview.blockers) == "table" and preview.blockers or {}
    if #blockers == 0 then
      add("阻碍/冲突   无（applicable=true）")
    else
      local parts = {}
      for i = 1, math.min(#blockers, 4) do
        local b = blockers[i]
        parts[#parts + 1] = tostring(b.code)
          .. (b.rule_id and ("(" .. tostring(b.rule_id) .. ")") or "")
      end
      if #blockers > 4 then
        parts[#parts + 1] = "…共" .. #blockers .. "项"
      end
      add("阻碍        " .. table.concat(parts, ", ") .. "（applicable=false）")
    end
    local conflicts = type(preview.conflicts) == "table" and preview.conflicts or {}
    if #conflicts > 0 then
      local ctext = {}
      for i = 1, math.min(#conflicts, 3) do
        ctext[#ctext + 1] = string.format("%s→%s[%s]", tostring(conflicts[i].source),
          tostring(conflicts[i].target), tostring(conflicts[i].state))
      end
      add("冲突        " .. table.concat(ctext, "  ") .. "（拆分提交不支持强制覆盖）")
    end
    local base_hits = type(preview.baseline) == "table" and type(preview.baseline.applied) == "table"
      and #preview.baseline.applied or 0
    local prop_hits = type(preview.proposed) == "table" and type(preview.proposed.applied) == "table"
      and #preview.proposed.applied or 0
    add(string.format("样本        %s  当前命中=%d  拟变更后命中=%d",
      preview.simulated and "示例文本" or "样本文本", base_hits, prop_hits))
    if preview.applicable and type(preview.preview_token) == "string" and preview.preview_token ~= "" then
      add("预览令牌    已绑定（提交自动携带；不在界面明文展示）")
    else
      add("预览令牌    无（不可提交）")
    end
  else
    add("当前规则    （读取预览中…）")
    add("拟改为      ")
    add("会替换      ")
    add("未覆盖      ")
    add("阻碍/冲突   ")
  end
  if self.error_line and self.error_line ~= "" then
    add("状态        " .. self.error_line)
  elseif self.saving then
    add("状态        正在提交事务…")
  elseif self.loading then
    add("状态        正在加载只读预览…（保存已禁用）")
  elseif self.status_line and self.status_line ~= "" then
    add("状态        " .. self.status_line)
  elseif preview and not preview.applicable then
    add("状态        该变更当前不可应用，按 s 也不会写入；Esc 取消")
  else
    add("状态        确认无误后按 s 写入（立即生效）；Esc 放弃（零写入）")
  end
  add("s 确认写入   j/k 换候选   q/Esc 取消（零写入）")
  return lines
end

function SplitPreview:_render()
  if self.closed or not (self.bufnr and vim.api.nvim_buf_is_valid(self.bufnr)) then
    return
  end
  local lines = self:_build_lines()
  self.lines = lines
  vim.api.nvim_set_option_value("modifiable", true, { buf = self.bufnr })
  vim.api.nvim_buf_set_lines(self.bufnr, 0, -1, false, lines)
  vim.api.nvim_set_option_value("modifiable", false, { buf = self.bufnr })
  if self.winid and vim.api.nvim_win_is_valid(self.winid) then
    local height = math.max(8, math.min(20, #lines, math.max(8, vim.o.lines - 4)))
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

function SplitPreview:_load_preview()
  if self.closed then
    return
  end
  self.preview_seq = self.preview_seq + 1
  local seq = self.preview_seq
  self.loading = true
  self.saving = false
  self.preview = nil
  self.error_line = nil
  self.status_line = nil
  self:_render()
  local candidate = self:_current_candidate()
  local argv
  if candidate.restore then
    local ok_encode, encoded = pcall(vim.json.encode, candidate.restore)
    if not ok_encode then
      self.loading = false
      self.error_line = "反向描述编码失败"
      self:_render()
      return
    end
    argv = { "split-preview", "--restore", encoded }
  else
    argv = { "split-preview", "--id", candidate.rule_id }
  end
  local sample = self.opts.sample_text
  if type(sample) == "string" and sample ~= "" and #sample <= 16384 then
    argv[#argv + 1] = "--text"
    argv[#argv + 1] = sample
  end
  self.client.memory(self.cfg, argv, function(ok, err, res)
    if self.closed or seq ~= self.preview_seq then
      return
    end
    self.loading = false
    if not ok or type(res) ~= "table" or type(res.preview) ~= "table" then
      self.preview = nil
      self.error_line = "拆分预览失败：" .. tostring(err and err.code or "invalid_response")
      self:_render()
      return
    end
    local preview = res.preview
    if candidate.rule_id and preview.rule_id ~= candidate.rule_id then
      self.preview = nil
      self.error_line = "返回的规则 ID 与请求不一致"
      self:_render()
      return
    end
    if self.opts.db_generation and preview.db_generation
      and preview.db_generation ~= self.opts.db_generation then
      self.preview = nil
      self.error_line = "库代次已变化，保存已禁用"
      self:_render()
      return
    end
    self.preview = preview
    self.error_line = nil
    self:_render()
  end)
end

function SplitPreview:switch_candidate(delta)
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
  self:_load_preview()
  return true
end

local function record_reverse(res, rule_id)
  if type(res) ~= "table" or type(res.reverse) ~= "table" then
    return
  end
  pcall(function()
    local session_mod = require("s2t.memory.session")
    if type(session_mod.remember_split_reverse) == "function" then
      session_mod.remember_split_reverse(res.reverse)
    end
    if type(session_mod.remove_split_candidates_for_rule) == "function" then
      session_mod.remove_split_candidates_for_rule(rule_id or res.reverse.rule_id)
    end
  end)
end

function SplitPreview:save()
  if self.closed then
    return
  end
  if self.loading then
    notify.info("预览尚未完成，暂不能保存")
    return
  end
  if self.saving then
    notify.info("正在提交，请勿重复操作")
    return
  end
  local preview = self.preview
  if not preview then
    notify.warn("预览不可用，无法保存：" .. tostring(self.error_line or "unknown"))
    return
  end
  if preview.applicable ~= true or type(preview.blockers) ~= "table"
    or #preview.blockers > 0 or type(preview.preview_token) ~= "string"
    or preview.preview_token == "" then
    notify.warn("当前拆分预览不可提交（applicable=false 或缺少令牌），不会写入")
    return
  end
  local candidate = self:_current_candidate()
  local argv
  if candidate.restore then
    argv = {
      "split-apply", "--restore", vim.json.encode(candidate.restore),
      "--preview-token", preview.preview_token,
      "--db-generation", preview.db_generation,
    }
  else
    argv = {
      "split-apply", "--id", preview.rule_id,
      "--expected-revision", tostring(preview.expected_revision),
      "--preview-token", preview.preview_token,
      "--db-generation", preview.db_generation,
    }
  end
  self.saving = true
  self.error_line = nil
  self.status_line = "正在提交事务…"
  self:_render()
  local seq = self.preview_seq
  self.client.memory(self.cfg, argv, function(ok, err, res)
    if self.closed then
      return
    end
    self.saving = false
    if seq ~= self.preview_seq then
      return
    end
    if ok and type(res) == "table" then
      candidate.saved = true
      self.save_outcome = { status = "success", res = vim.deepcopy(res), reverse = vim.deepcopy(res.reverse) }
      record_reverse(res, preview.rule_id)
      if type(self.opts.on_saved) == "function" then
        pcall(self.opts.on_saved, vim.deepcopy(candidate), vim.deepcopy(res), vim.deepcopy(res.reverse))
      end
      notify.info(string.format(
        "已确认拆分规则变更（%s → %s，rev %s）；本会话可反向恢复",
        tostring(res.rule and res.rule.source), tostring(res.rule and res.rule.target),
        tostring(res.rule and res.rule.revision)))
      self:close()
      return
    end
    local code = tostring(err and err.code or "unknown_error")
    if UNKNOWN_CODES[code] then
      self.status_line = "写入结果未知（" .. code .. "），请到记忆管理复核；本次不自动重试"
      self.error_line = nil
      self:_render()
      notify.warn("拆分写入结果未知（" .. code .. "），请复核；本次不自动重试")
      return
    end
    if STALE_CODES[code] then
      self.status_line = "未写入（" .. code .. "），正在刷新预览"
      self:_load_preview()
      self.status_line = "状态已变化并已刷新预览，请核对后重新按 s 确认"
      self:_render()
      notify.warn("拆分提交被安全拒绝（" .. code .. "），已刷新预览，请重新确认")
      return
    end
    self.error_line = "拆分提交失败：" .. code
    self.status_line = nil
    self:_render()
    notify.warn("拆分提交失败：" .. code)
  end)
end

function SplitPreview:close()
  if self.closed then
    return
  end
  self.closed = true
  self.preview_seq = self.preview_seq + 1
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

function SplitPreview:is_alive()
  return not self.closed and self.winid ~= nil and vim.api.nvim_win_is_valid(self.winid)
end

function SplitPreview:get_state()
  return {
    index = self.index,
    total = #self.candidates,
    loading = self.loading,
    saving = self.saving,
    preview = vim.deepcopy(self.preview),
    status_line = self.status_line,
    error_line = self.error_line,
    closed = self.closed,
    save_outcome = vim.deepcopy(self.save_outcome),
  }
end

function SplitPreview:get_lines()
  return vim.deepcopy(self.lines or {})
end

return M
