---Management panel for s2t-memory review/learning/conflict/stats (U4).
---Keeps existing :S2TMemory subcommands intact; this panel backs the
---no-argument entry and never initializes a database on its own.
local notify = require("s2t.ui.notify")

local M = {}

local TABS = {
  { id = "pending", label = "待审核" },
  { id = "active", label = "已生效" },
  { id = "learning", label = "学习中" },
  { id = "conflict", label = "冲突" },
  { id = "stats", label = "统计" },
}

local function safe_text(value, fallback)
  if value == nil or value == vim.NIL then
    return fallback or ""
  end
  if type(value) == "string" then
    return value:gsub("[\r\n]", " ")
  end
  return tostring(value)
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

local function rule_conflict_count(rule)
  if type(rule) ~= "table" or type(rule.conflicts) ~= "table" then
    return 0
  end
  return #rule.conflicts
end

local function conflict_summary(rule)
  local parts = {}
  for _, item in ipairs(type(rule.conflicts) == "table" and rule.conflicts or {}) do
    parts[#parts + 1] = string.format("%s→%s[%s]",
      safe_text(item.source), safe_text(item.target), safe_text(item.state))
  end
  return #parts > 0 and table.concat(parts, ",") or ""
end

local Panel = {}
Panel.__index = Panel

function M.open(opts)
  opts = opts or {}
  local ok_client, client = pcall(require, "s2t.memory.client")
  if not ok_client then
    notify.warn("记忆客户端不可用")
    return nil
  end
  local cfg = opts.cfg
  if not cfg then
    local ok, config = pcall(require, "s2t.config")
    local full = ok and config.get() or {}
    cfg = type(full) == "table" and type(full.memory) == "table" and full.memory or {}
  end
  local self = setmetatable({
    opts = opts,
    cfg = cfg,
    client = opts.client or client,
    tab = 1,
    items = {},
    selected_index = 1,
    selected_id = nil,
    selected_ids = {},
    detail_lines = {},
    detail_source = nil,
    empty_state = nil,
    error_state = nil,
    loading = true,
    load_seq = 0,
    closed = false,
    winid = nil,
    bufnr = nil,
    width = math.min(100, math.max(24, vim.o.columns - 4)),
    height = math.min(30, math.max(4, vim.o.lines - 4)),
    stats_lines = {},
    reselect_ids = nil,
    pending_confirm = nil,
  }, Panel)
  self:_open_window()
  if self.closed then
    return nil
  end
  self:load_tab(1)
  return self
end

function Panel:_open_window()
  local row = math.max(0, math.floor((vim.o.lines - self.height) / 2) - 1)
  local col = math.max(0, math.floor((vim.o.columns - self.width) / 2))
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buf })
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = buf })
  vim.api.nvim_set_option_value("modifiable", false, { buf = buf })
  vim.api.nvim_set_option_value("swapfile", false, { buf = buf })
  local ok, win = pcall(vim.api.nvim_open_win, buf, true, {
    relative = "editor",
    row = row,
    col = col,
    width = self.width,
    height = self.height,
    style = "minimal",
    border = "rounded",
    title = " 记忆管理 ",
    title_pos = "center",
    focusable = true,
    zindex = 65,
  })
  if not ok then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    self.closed = true
    return
  end
  self.winid = win
  self.bufnr = buf
  pcall(function() vim.w[win].s2t_owned_child = true end)
  vim.api.nvim_set_option_value("wrap", false, { win = win })
  vim.api.nvim_set_option_value("winblend", 5, { win = win })
  pcall(vim.api.nvim_set_hl, 0, "S2TMemorySelected", { reverse = true, default = true })
  pcall(vim.api.nvim_set_hl, 0, "S2TMemoryTab", { bold = true, default = true })
  self:_install_keymaps()
end

function Panel:_install_keymaps()
  local buf = self.bufnr
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local function move(delta)
    if #self.items == 0 then
      return
    end
    self.selected_index = math.max(1, math.min(#self.items, (self.selected_index or 1) + delta))
    self.selected_id = self.items[self.selected_index].id
    self:_render()
  end
  vim.keymap.set("n", "j", function() move(1) end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "k", function() move(-1) end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "<Down>", function() move(1) end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "<Up>", function() move(-1) end, { buffer = buf, nowait = true, silent = true })
  for i = 1, #TABS do
    vim.keymap.set("n", tostring(i), function()
      self:load_tab(i)
    end, { buffer = buf, nowait = true, silent = true })
  end
  vim.keymap.set("n", "<Tab>", function()
    self:load_tab((self.tab % #TABS) + 1)
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", " ", function()
    self:toggle_select()
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "<Space>", function()
    self:toggle_select()
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "<CR>", function()
    self:activate_current()
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "a", function()
    self:approve_action()
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "r", function()
    self:reject_current()
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "d", function()
    self:disable_current()
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "x", function()
    self:expand_split_current()
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "u", function()
    self:restore_split_current()
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "q", function()
    self:close()
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "<Esc>", function()
    if #self.detail_lines > 0 then
      self.detail_lines = {}
      self.detail_source = nil
      self:_render()
    else
      self:close()
    end
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "?", function()
    vim.api.nvim_echo({ {
      "j/k 移动  空格 选择  Enter 证据/预览  a 批准  r 拒绝  d 停用  x 拆分扩展(已生效)  u 恢复拆分  1-5 切页  q 退出",
      "Normal",
    } }, false, {})
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set({ "n", "i" }, "<C-s>", function()
    notify.info("管理面板中无发送动作")
  end, { buffer = buf, nowait = true, silent = true })
end

function Panel:_tab()
  return TABS[self.tab]
end

function Panel:_set_loading(loading)
  self.loading = loading == true
  self.error_state = nil
  if loading then
    self.empty_state = nil
  end
  self:_render()
end

function Panel:_apply_load_error(err)
  local code = tostring(type(err) == "table" and err.code or err or "unknown_error")
  self.loading = false
  self.items = {}
  self.stats_lines = {}
  self.detail_lines = {}
  if code == "not_ready" or code == "not_found" then
    self.empty_state = "uninitialized"
    self.error_state = nil
  else
    self.empty_state = nil
    self.error_state = code
  end
  self:_render()
end

function Panel:_finish_load(items, stats_lines)
  self.loading = false
  self.error_state = nil
  self.items = items or {}
  self.stats_lines = stats_lines or {}
  if #self.items == 0 and #self.stats_lines == 0 then
    self.empty_state = "empty"
  else
    self.empty_state = nil
  end
  -- Preserve selection by ID, applying pending re-selection after batch errors.
  local selected = {}
  for _, item in ipairs(self.items) do
    selected[item.id] = item
  end
  if self.reselect_ids then
    local kept = {}
    for _, id in ipairs(self.reselect_ids) do
      if selected[id] and selected[id].selectable then
        self.selected_ids[id] = true
        kept[#kept + 1] = id
      end
    end
    self.reselect_ids = #kept > 0 and kept or nil
  end
  local cleaned = {}
  for id in pairs(self.selected_ids) do
    if selected[id] and selected[id].selectable then
      cleaned[id] = true
    end
  end
  self.selected_ids = cleaned
  if self.selected_id and selected[self.selected_id] then
    for index, item in ipairs(self.items) do
      if item.id == self.selected_id then
        self.selected_index = index
        break
      end
    end
  else
    self.selected_index = 1
    self.selected_id = self.items[1] and self.items[1].id or nil
  end
  self:_render()
end

function Panel:load_tab(index)
  if self.closed then
    return
  end
  index = tonumber(index) or self.tab
  if index < 1 or index > #TABS then
    return
  end
  self.tab = index
  self.load_seq = self.load_seq + 1
  local seq = self.load_seq
  local tab_id = TABS[index].id
  self.loading = true
  self.items = {}
  self.stats_lines = {}
  self.selected_id = nil
  self.selected_index = 1
  self.detail_lines = {}
  self.detail_source = nil
  self.selected_ids = {}
  self.empty_state = nil
  self.error_state = nil
  self:_render()

  local function alive()
    return not self.closed and seq == self.load_seq and self.tab == index
  end

  if tab_id == "pending" or tab_id == "conflict" then
    self.client.memory(self.cfg, { "review" }, function(ok, err, res)
      if not alive() then
        return
      end
      if not ok then
        self:_apply_load_error(err)
        return
      end
      local items = {}
      for _, rule in ipairs(type(res) == "table" and res.rules or {}) do
        local conflicts = rule_conflict_count(rule)
        local is_conflict = rule.state == "paused" or conflicts > 0
        if (tab_id == "pending" and not is_conflict and rule.state == "pending")
          or (tab_id == "conflict" and is_conflict) then
          items[#items + 1] = {
            id = rule.id,
            kind = "rule",
            rule = vim.deepcopy(rule),
            source = rule.source,
            target = rule.target,
            state = rule.state,
            revision = rule.revision,
            match_mode = rule.match_mode,
            conflicts = conflicts,
            selectable = tab_id == "pending" and not is_conflict and rule.state == "pending",
            label = is_conflict and "冲突/暂停" or "待审核",
          }
        end
      end
      self:_finish_load(items)
    end)
    return
  end

  if tab_id == "active" then
    self.client.memory(self.cfg, { "list", "--state", "active" }, function(ok, err, res)
      if not alive() then
        return
      end
      if not ok then
        self:_apply_load_error(err)
        return
      end
      local items = {}
      for _, rule in ipairs(type(res) == "table" and res.rules or {}) do
        items[#items + 1] = {
          id = rule.id,
          kind = "rule",
          rule = vim.deepcopy(rule),
          source = rule.source,
          target = rule.target,
          state = rule.state,
          revision = rule.revision,
          match_mode = rule.match_mode,
          conflicts = rule_conflict_count(rule),
          selectable = false,
          label = "已生效",
        }
      end
      self:_finish_load(items)
    end)
    return
  end

  if tab_id == "learning" then
    self.client.command(self.cfg, { "observations", "list", "--show-words" }, function(ok, err, res)
      if not alive() then
        return
      end
      if not ok then
        self:_apply_load_error(err)
        return
      end
      local items = {}
      local seen = {}
      for _, obs in ipairs(type(res) == "table" and res.observations or {}) do
        if type(obs) == "table" and type(obs.source) == "string" and type(obs.target) == "string" then
          local key = obs.source .. "\0" .. obs.target
          seen[key] = true
          items[#items + 1] = {
            id = "obs:" .. key,
            kind = "observation",
            source = obs.source,
            target = obs.target,
            state = obs.state or "insufficient",
            category = obs.category,
            votes = obs.votes,
            occurrences = obs.occurrences,
            days = obs.days,
            selectable = false,
            label = "观察:" .. safe_text(obs.state, "unknown"),
          }
        end
      end
      local project_id = self.opts.project_id
      if project_id == nil then
        local ok_ctx, context_mod = pcall(require, "s2t.memory.context")
        if ok_ctx and type(context_mod.lookup_project_for_dir) == "function" then
          local project = context_mod.lookup_project_for_dir(vim.fn.getcwd())
          project_id = project and project.id or nil
        elseif ok_ctx and type(context_mod.project_for_dir) == "function" then
          local project = context_mod.project_for_dir(vim.fn.getcwd())
          project_id = project and project.id or nil
        end
      end
      local ok_session, session_mod = pcall(require, "s2t.memory.session")
      if ok_session and type(session_mod.session_candidates) == "function" then
        for _, item in ipairs(session_mod.session_candidates(project_id)) do
          local is_split = type(item.split) == "table"
          local key
          if is_split then
            key = "split:" .. tostring(item.split.rule_id or "") .. ":"
              .. tostring(item.source) .. "\0" .. tostring(item.target)
          else
            key = tostring(item.source) .. "\0" .. tostring(item.target)
          end
          if not seen[key] then
            seen[key] = true
            local label = "瞬时建议"
            if is_split then
              label = item.split.applicable and "拆分扩展建议" or "拆分受阻/待选"
            end
            items[#items + 1] = {
              id = "suggest:" .. key,
              kind = "session_candidate",
              source = item.source,
              target = item.target,
              state = item.kind or "suggestion",
              reason = item.reason,
              recommended_match_mode = item.recommended_match_mode,
              occurrences = item.occurrences,
              split = vim.deepcopy(item.split),
              selectable = false,
              label = label,
            }
          end
        end
      end
      self:_finish_load(items)
    end)
    return
  end

  -- stats
  self.client.command(self.cfg, { "stats" }, function(ok, err, res)
    if not alive() then
      return
    end
    if not ok then
      self:_apply_load_error(err)
      return
    end
    local lines = { "记忆统计" }
    local policy = type(res) == "table" and res.policy or {}
    lines[#lines + 1] = string.format("策略: mode=%s version=%s",
      safe_text(policy.mode, "—"), safe_text(policy.version, "—"))
    local window = type(res) == "table" and res.window or {}
    lines[#lines + 1] = string.format("窗口: %s 天", safe_text(window.days, "—"))
    lines[#lines + 1] = string.format("录音: %s", safe_text(res and res.recordings, "—"))
    local obs = type(res) == "table" and res.observations or {}
    lines[#lines + 1] = string.format("观察: votes=%s occurrences=%s pairs=%s",
      safe_text(obs.votes, "0"), safe_text(obs.occurrences, "0"), safe_text(obs.pairs, "0"))
    local feedback = type(res) == "table" and res.feedback or {}
    lines[#lines + 1] = string.format("反馈: kept=%s reverted=%s competing=%s unknown=%s",
      safe_text(feedback.kept, "0"), safe_text(feedback.reverted, "0"),
      safe_text(feedback.competing, "0"), safe_text(feedback.unknown, "0"))
    local rules = type(res) == "table" and res.rules or {}
    lines[#lines + 1] = string.format("规则: pending=%s active=%s paused=%s rejected=%s disabled=%s",
      safe_text(rules.pending, "0"), safe_text(rules.active, "0"), safe_text(rules.paused, "0"),
      safe_text(rules.rejected, "0"), safe_text(rules.disabled, "0"))
    self:_finish_load({}, lines)
  end)
end

function Panel:_current_item()
  return self.items[self.selected_index]
end

function Panel:_row_lines(inner)
  local lines = {}
  local row_map = {}
  local tab_id = self:_tab().id
  local header_parts = { "记忆管理" }
  for i, tab in ipairs(TABS) do
    if i == self.tab then
      header_parts[#header_parts + 1] = "[" .. tab.label .. "]"
    else
      header_parts[#header_parts + 1] = tab.label
    end
  end
  lines[#lines + 1] = truncate_display(table.concat(header_parts, "  "), inner)
  row_map[#row_map + 1] = false
  if tab_id == "pending" or tab_id == "conflict" or tab_id == "learning" then
    lines[#lines + 1] = truncate_display(
      "提示: 审核会展示词形，并可能按 CLI 规则停用冲突/替代规则", inner)
    row_map[#row_map + 1] = false
  end
  if self.loading then
    lines[#lines + 1] = "加载中…"
    row_map[#row_map + 1] = false
    return lines, row_map
  end
  if self.error_state then
    lines[#lines + 1] = "查询失败：" .. tostring(self.error_state)
    row_map[#row_map + 1] = false
    return lines, row_map
  end
  if self.empty_state == "uninitialized" then
    lines[#lines + 1] = "尚未初始化记忆库（无参 :S2TMemory 不自动建库；请先 :S2TMemory init）"
    row_map[#row_map + 1] = false
    return lines, row_map
  end
  if self.empty_state == "empty" and (tab_id ~= "stats" or #self.stats_lines == 0) then
    lines[#lines + 1] = "暂无数据"
    row_map[#row_map + 1] = false
    return lines, row_map
  end
  if tab_id == "stats" then
    for _, line in ipairs(self.stats_lines) do
      lines[#lines + 1] = truncate_display(line, inner)
      row_map[#row_map + 1] = false
    end
    return lines, row_map
  end
  for index, item in ipairs(self.items) do
    local selected = index == self.selected_index
    local arrow = selected and "› " or "  "
    local check = "  "
    if item.selectable then
      check = self.selected_ids[item.id] and "[x] " or "[ ] "
    elseif tab_id == "conflict" or item.conflicts and item.conflicts > 0 then
      check = "[!] "
    end
    local source = safe_text(item.source)
    local target = safe_text(item.target)
    local extra = ""
    if item.kind == "rule" then
      extra = string.format("  rev=%s mode=%s %s",
        tostring(item.revision), safe_text(item.match_mode, "exact"), safe_text(item.label, ""))
      if item.conflicts and item.conflicts > 0 and type(item.rule) == "table" then
        extra = extra .. "  " .. conflict_summary(item.rule)
      end
    elseif item.kind == "observation" then
      extra = string.format("  votes=%s occurrences=%s days=%s %s",
        tostring(item.votes or 0), tostring(item.occurrences or 0),
        tostring(item.days or 0), safe_text(item.category, ""))
    elseif item.kind == "session_candidate" then
      extra = string.format("  %s %s", safe_text(item.label, ""), safe_text(item.reason, ""))
      if type(item.split) == "table" and safe_text(item.split.proposed_source, "") ~= "" then
        extra = extra .. "  规则来源改为=" .. safe_text(item.split.proposed_source)
      end
    end
    local prefix = string.format("%s%s", arrow, check)
    lines[#lines + 1] = truncate_display(prefix .. source .. " → " .. target .. extra, inner)
    row_map[#row_map + 1] = index
  end
  return lines, row_map
end

function Panel:_render()
  if self.closed or not (self.bufnr and vim.api.nvim_buf_is_valid(self.bufnr)) then
    return
  end
  local inner = self.width - 2
  local lines, row_map = self:_row_lines(inner)
  local tab_id = self:_tab().id
  if #self.detail_lines > 0 then
    lines[#lines + 1] = truncate_display("── 证据: " .. safe_text(self.detail_source) .. " ──", inner)
    row_map[#row_map + 1] = false
    for _, line in ipairs(self.detail_lines) do
      lines[#lines + 1] = truncate_display(line, inner)
      row_map[#row_map + 1] = false
    end
  end
  local footer = tab_id == "pending" and "空格 选择 Enter 证据 a 审核所选 r 拒绝 d 停用 q 退出"
    or (tab_id == "learning" and "Enter 预览/证据 x 对规则扩展拆分 1-5 切页 j/k 移动 q 退出"
      or (tab_id == "active" and "Enter 证据 x 首字母拆分扩展 u 恢复最近拆分 1-5 切页 q 退出"
        or "Enter 证据 a 批准 r 拒绝 d 停用 1-5 切页 j/k 移动 q 退出"))
  lines[#lines + 1] = truncate_display(footer, inner)
  row_map[#row_map + 1] = false
  vim.api.nvim_set_option_value("modifiable", true, { buf = self.bufnr })
  vim.api.nvim_buf_set_lines(self.bufnr, 0, -1, false, lines)
  vim.api.nvim_set_option_value("modifiable", false, { buf = self.bufnr })
  local ns = vim.api.nvim_create_namespace("s2t-memory-review")
  vim.api.nvim_buf_clear_namespace(self.bufnr, ns, 0, -1)
  for row, item_index in ipairs(row_map) do
    if item_index and item_index == self.selected_index then
      pcall(vim.api.nvim_buf_set_extmark, self.bufnr, ns, row - 1, 0, {
        line_hl_group = "S2TMemorySelected",
      })
    end
  end
  if self.winid and vim.api.nvim_win_is_valid(self.winid) then
    local height = math.min(self.height, math.max(6, #lines))
    pcall(vim.api.nvim_win_set_config, self.winid, {
      relative = "editor",
      row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
      col = math.max(0, math.floor((vim.o.columns - self.width) / 2)),
      width = self.width,
      height = height,
    })
  end
end

function Panel:get_lines()
  if self.bufnr and vim.api.nvim_buf_is_valid(self.bufnr) then
    return vim.api.nvim_buf_get_lines(self.bufnr, 0, -1, false)
  end
  return {}
end

function Panel:get_state()
  return {
    tab = self.tab,
    tab_id = self:_tab().id,
    items = vim.deepcopy(self.items),
    selected_index = self.selected_index,
    selected_id = self.selected_id,
    selected_ids = vim.deepcopy(self.selected_ids),
    loading = self.loading,
    empty_state = self.empty_state,
    error_state = self.error_state,
    detail_lines = vim.deepcopy(self.detail_lines),
    detail_source = self.detail_source,
    closed = self.closed,
  }
end

function Panel:set_tab(index)
  self:load_tab(index)
end

function Panel:select_id(id)
  for index, item in ipairs(self.items) do
    if item.id == id then
      self.selected_index = index
      self.selected_id = id
      self:_render()
      return true
    end
  end
  return false
end

function Panel:toggle_select()
  local tab_id = self:_tab().id
  local item = self:_current_item()
  if tab_id ~= "pending" or not item then
    notify.info("仅待审核项支持选择")
    return
  end
  if not item.selectable then
    notify.warn("冲突/暂停项需单独处理，不能混入批量审批")
    return
  end
  if self.selected_ids[item.id] then
    self.selected_ids[item.id] = nil
  else
    self.selected_ids[item.id] = true
  end
  self:_render()
end

function Panel:_selected_items()
  local out = {}
  for _, item in ipairs(self.items) do
    if self.selected_ids[item.id] then
      out[#out + 1] = item
    end
  end
  return out
end

function Panel:_approve_batch(items)
  if #items == 0 then
    return
  end
  local same_source = {}
  for _, item in ipairs(items) do
    local target_key = same_source[item.source]
    if target_key and target_key ~= item.target then
      notify.warn("同一来源存在多个目标，不能混入批量审批；请单独处理")
      return
    end
    same_source[item.source] = item.target
  end
  local prompt_lines = {
    "将批准以下规则（立即生效；会展示词形，并可能按 CLI 规则停用冲突规则）：",
  }
  local payload_items = {}
  for _, item in ipairs(items) do
    prompt_lines[#prompt_lines + 1] = string.format("%s → %s (rev %s)",
      safe_text(item.source), safe_text(item.target), tostring(item.revision))
    payload_items[#payload_items + 1] = {
      id = item.id,
      expected_revision = item.revision,
    }
  end
  local ids = {}
  for _, item in ipairs(items) do
    ids[#ids + 1] = item.id
  end
  vim.ui.select({ "取消", string.format("确认批准所选 %d 项", #items) }, {
    prompt = table.concat(prompt_lines, " | "),
  }, function(choice)
    if self.closed or not choice or not tostring(choice):find("确认批准", 1, true) then
      return
    end
    self.client.memory(self.cfg, { "approve-batch" }, {
      v = 1,
      confirm_conflict = false,
      items = payload_items,
    }, function(ok, err, res)
      if self.closed then
        return
      end
      if not ok then
        local code = tostring(err and err.code or "unknown_error")
        notify.warn("批量批准失败（" .. code .. "），整批未批准；已刷新，请按 ID 核对后重试")
        if code == "timeout" or code == "cancelled" or code == "invalid_response"
          or code == "cli_unavailable" or code == "cli_failed" then
          notify.warn("批量批准结果未知，请复核后重试，本次不自动重试")
        end
        self.reselect_ids = ids
        self:load_tab(self.tab)
        return
      end
      local approved = type(res) == "table" and type(res.approved) == "table" and res.approved or {}
      notify.info(string.format("已批准 %d 条规则", #approved))
      self.selected_ids = {}
      self:load_tab(self.tab)
    end)
  end)
end

function Panel:_reread_rule(id, expected_revision, cb)
  self.client.memory(self.cfg, { "list" }, function(ok, err, res)
    if self.closed then
      return
    end
    if not ok then
      notify.warn("复核规则失败：" .. tostring(err and err.code or "unknown_error"))
      cb(false, "query_failed")
      return
    end
    local found = nil
    for _, rule in ipairs(type(res) == "table" and type(res.rules) == "table" and res.rules or {}) do
      if rule.id == id then
        found = rule
        break
      end
    end
    if not found then
      notify.warn("规则已不存在，请复核后重试")
      cb(false, "missing")
      return
    end
    if expected_revision and found.revision ~= expected_revision then
      notify.warn("规则版本已变化（期望 " .. tostring(expected_revision)
        .. "，当前 " .. tostring(found.revision) .. "），已停止，请复核")
      cb(false, "revision", found, res.rules)
      return
    end
    cb(true, nil, found, type(res) == "table" and res.rules or {})
  end)
end

function Panel:_approve_single(item)
  self:_reread_rule(item.id, item.revision, function(ok, code, rule, all_rules)
    if not ok then
      self:load_tab(self.tab)
      return
    end
    local findings = {}
    for _, other in ipairs(type(all_rules) == "table" and all_rules or {}) do
      if other.id ~= item.id and other.state == "active"
        and other.source == rule.source and other.target ~= rule.target then
        findings[#findings + 1] = other
      end
    end
    local needs_conflict = item.conflicts > 0 or #findings > 0
      or (type(rule.conflicts) == "table" and #rule.conflicts > 0)
    local prompt = string.format("批准 %s → %s（rev %s）为长期规则？",
      safe_text(rule.source), safe_text(rule.target), tostring(rule.revision))
    if needs_conflict then
      local lines = { prompt .. " 立即生效，并可能停用/替代以下冲突规则：" }
      for _, other in ipairs(findings) do
        lines[#lines + 1] = string.format("%s → %s（ID %s rev %s）",
          safe_text(other.source), safe_text(other.target), safe_text(other.id),
          tostring(other.revision or "?"))
      end
      if #findings == 0 and type(rule.conflicts) == "table" then
        for _, conflict in ipairs(rule.conflicts) do
          lines[#lines + 1] = string.format("%s → %s（%s，ID %s rev %s）",
            safe_text(conflict.source), safe_text(conflict.target),
            safe_text(conflict.state), safe_text(conflict.rule_id),
            tostring(conflict.revision or "?"))
        end
      end
      prompt = table.concat(lines, " | ")
    end
    vim.ui.select({ "取消", "确认批准" }, { prompt = prompt }, function(choice)
      if self.closed or choice ~= "确认批准" then
        return
      end
      -- Re-read immediately before writing (CLI approve accepts expected
      -- revision, but re-reading still protects against stale UI state).
      self:_reread_rule(item.id, item.revision, function(ok2, code2, fresh)
        if not ok2 then
          self:load_tab(self.tab)
          return
        end
        local argv = { "approve", item.id, "--expected-revision", tostring(fresh.revision) }
        if needs_conflict then
          table.insert(argv, "--confirm-conflict")
        end
        self.client.memory(self.cfg, argv, function(ok3, err3)
          if self.closed then
            return
          end
          if not ok3 then
            local err_code = tostring(err3 and err3.code or "unknown_error")
            if err_code == "timeout" or err_code == "cancelled" or err_code == "invalid_response"
              or err_code == "cli_unavailable" or err_code == "cli_failed" then
              notify.warn("批准结果未知（" .. err_code .. "），请复核；本次不自动重试")
            else
              notify.warn("批准失败：" .. err_code)
            end
            self:load_tab(self.tab)
            return
          end
          notify.info("已批准规则")
          self:load_tab(self.tab)
        end)
      end)
    end)
  end)
end

function Panel:approve_action()
  local tab_id = self:_tab().id
  if tab_id ~= "pending" and tab_id ~= "conflict" then
    notify.info("仅待审核/冲突项支持批准")
    return
  end
  local selected = self:_selected_items()
  if tab_id == "pending" and #selected > 0 then
    self:_approve_batch(selected)
    return
  end
  local item = self:_current_item()
  if not item then
    notify.info("没有可批准的规则")
    return
  end
  if tab_id == "pending" and not item.selectable then
    notify.warn("该项需单独处理")
    return
  end
  self:_approve_single(item)
end

function Panel:_reject_or_disable(action)
  local item = self:_current_item()
  if not item or item.kind ~= "rule" then
    notify.info("仅规则项支持该操作")
    return
  end
  local verb = action == "reject" and "拒绝" or "停用"
  self:_reread_rule(item.id, item.revision, function(ok, code, rule)
    if not ok then
      self:load_tab(self.tab)
      return
    end
    local prompt = string.format("%s规则 %s → %s（ID %s，rev %s）？立即生效，取消发送不会撤销。",
      verb, safe_text(rule.source), safe_text(rule.target), safe_text(rule.id), tostring(rule.revision))
    vim.ui.select({ "取消", "确认" .. verb }, { prompt = prompt }, function(choice)
      if self.closed or choice ~= "确认" .. verb then
        return
      end
      -- Re-read once more right before the ID-only reject/disable call.
      self:_reread_rule(item.id, item.revision, function(ok2, code2, fresh)
        if not ok2 then
          self:load_tab(self.tab)
          return
        end
        self.client.memory(self.cfg, { action, item.id }, function(ok3, err3)
          if self.closed then
            return
          end
          if not ok3 then
            local err_code = tostring(err3 and err3.code or "unknown_error")
            if err_code == "timeout" or err_code == "cancelled" or err_code == "invalid_response"
              or err_code == "cli_unavailable" or err_code == "cli_failed" then
              notify.warn(verb .. "结果未知（" .. err_code .. "），请复核；本次不自动重试")
            else
              notify.warn(verb .. "失败：" .. err_code)
            end
            self:load_tab(self.tab)
            return
          end
          notify.info("已" .. verb .. "规则")
          self:load_tab(self.tab)
        end)
      end)
    end)
  end)
end

function Panel:reject_current()
  self:_reject_or_disable("reject")
end

function Panel:disable_current()
  self:_reject_or_disable("disable")
end

function Panel:show_detail_for(item, lines)
  self.detail_source = item and item.source or self.detail_source
  self.detail_lines = lines or {}
  self:_render()
end

function Panel:show_evidence(item)
  if not item then
    return
  end
  local source = item.source
  self.client.command(self.cfg, { "explain", "--source", source }, function(ok, err, res)
    if self.closed then
      return
    end
    if not ok then
      local code = tostring(err and err.code or "unknown_error")
      if code == "not_ready" or code == "not_found" then
        self:show_detail_for(item, { "暂无数据（记忆库未初始化）" })
      else
        self:show_detail_for(item, { "证据查询失败：" .. code })
      end
      return
    end
    local lines = {}
    lines[#lines + 1] = "状态: " .. safe_text(res and res.status, "unknown")
    if type(res) == "table" and type(res.reasons) == "table" and #res.reasons > 0 then
      lines[#lines + 1] = "原因: " .. table.concat(res.reasons, ", ")
    end
    if type(res) == "table" and type(res.pairs) == "table" then
      for _, pair in ipairs(res.pairs) do
        lines[#lines + 1] = string.format("词对 %s  category=%s votes=%s occurrences=%s days=%s%s",
          safe_text(pair.target), safe_text(pair.category, "—"),
          tostring(pair.votes or 0), tostring(pair.occurrences or 0), tostring(pair.days or 0),
          pair.rule and (" rule=" .. safe_text(pair.rule.id) .. " rev=" .. tostring(pair.rule.revision or "?")) or "")
      end
    end
    if type(res) == "table" and type(res.rules) == "table" then
      for _, rule in ipairs(res.rules) do
        lines[#lines + 1] = string.format("规则 %s state=%s rev=%s", safe_text(rule.id),
          safe_text(rule.state), tostring(rule.revision or "?"))
      end
    end
    if type(res) == "table" and type(res.competing_targets) == "table" and #res.competing_targets > 0 then
      local targets = {}
      for _, target in ipairs(res.competing_targets) do
        targets[#targets + 1] = type(target) == "table" and safe_text(target.target or target) or safe_text(target)
      end
      lines[#lines + 1] = "竞争目标: " .. table.concat(targets, ", ")
    end
    if #lines == 0 then
      lines[1] = "暂无数据"
    end
    self:show_detail_for(item, lines)
  end)
end

function Panel:_open_split_preview(opts)
  local ok_mod, split_mod = pcall(require, "s2t.ui.nui.memory_split_preview")
  if not ok_mod or type(split_mod.open) ~= "function" then
    notify.warn("拆分预览窗口不可用")
    return
  end
  local self_ref = self
  local open_opts = vim.tbl_extend("force", {
    cfg = self.cfg,
    client = self.client,
    on_close = function()
      if not self_ref.closed then
        self_ref:load_tab(self_ref.tab)
      end
    end,
  }, opts or {})
  split_mod.open(open_opts)
end

function Panel:expand_split_for_rule(rule_id)
  if type(rule_id) ~= "string" or rule_id == "" then
    notify.warn("缺少规则 ID，无法预览拆分扩展")
    return
  end
  self:_open_split_preview({ rule_id = rule_id })
end

function Panel:_open_split_candidate(item)
  local split = item.split
  if type(split) ~= "table" then
    return
  end
  if type(split.rule_id) == "string" and split.rule_id ~= "" then
    self:expand_split_for_rule(split.rule_id)
    return
  end
  local ids = type(split.candidate_rule_ids) == "table" and split.candidate_rule_ids or {}
  if #ids == 0 then
    self:show_detail_for(item, {
      "拆分建议不可直接预览（原因: " .. safe_text(item.reason, "unknown") .. "）",
      "观察来源: " .. safe_text(item.source) .. "，目标: " .. safe_text(item.target),
    })
    return
  end
  local choices = vim.deepcopy(ids)
  choices[#choices + 1] = "取消"
  vim.ui.select(choices, {
    prompt = string.format("候选规则存在歧义（%s），请选择要只读预览的规则 ID：", tostring(item.reason)),
  }, function(choice)
    if choice and choice ~= "取消" then
      self:expand_split_for_rule(choice)
    end
  end)
end

function Panel:expand_split_current()
  local item = self:_current_item()
  local tab_id = self:_tab().id
  if tab_id == "learning" and item and type(item.split) == "table" then
    self:_open_split_candidate(item)
    return
  end
  if tab_id ~= "active" or not item or item.kind ~= "rule" then
    notify.info("请在「已生效」页选中一条 active 规则后预览首字母拆分扩展")
    return
  end
  self:expand_split_for_rule(item.id)
end

function Panel:restore_split_current()
  local item = self:_current_item()
  local tab_id = self:_tab().id
  if tab_id ~= "active" or not item or item.kind ~= "rule" then
    notify.info("请在「已生效」页选中规则后按 u 恢复本会话记录的拆分变更")
    return
  end
  local ok_session, session_mod = pcall(require, "s2t.memory.session")
  local descriptor = ok_session and type(session_mod.split_reverse_for_rule) == "function"
    and session_mod.split_reverse_for_rule(item.id) or nil
  if not descriptor then
    notify.info("本会话暂无该规则的拆分反向描述；可用手动保存的 JSON 执行 :S2TMemory split-restore --restore '<JSON>'")
    return
  end
  self:_open_split_preview({ restore = descriptor })
end

function Panel:activate_current()
  local item = self:_current_item()
  if not item then
    notify.info("没有可查看的条目")
    return
  end
  local tab_id = self:_tab().id
  if tab_id == "learning" then
    if type(item.split) == "table" then
      self:_open_split_candidate(item)
      return
    end
    if item.kind == "session_candidate"
      or (item.kind == "observation" and (item.state == "ready" or item.state == "conflict")) then
      local preview_mod = require("s2t.ui.nui.memory_preview")
      preview_mod.open({
        cfg = self.cfg,
        client = self.client,
        candidates = { {
          source = item.source,
          target = item.target,
          reason = item.reason or (item.kind == "observation" and ("observation_" .. tostring(item.state)) or nil),
          recommended_match_mode = item.recommended_match_mode,
        } },
        on_close = function()
          if not self.closed then
            self:load_tab(self.tab)
          end
        end,
      })
      return
    end
    self:show_evidence(item)
    return
  end
  if item.kind == "rule" then
    self:show_evidence(item)
  else
    self:show_evidence(item)
  end
end

function Panel:is_alive()
  return not self.closed and self.winid ~= nil and vim.api.nvim_win_is_valid(self.winid)
end

function Panel:close()
  if self.closed then
    return
  end
  self.closed = true
  if self.winid and vim.api.nvim_win_is_valid(self.winid) then
    pcall(vim.api.nvim_win_close, self.winid, true)
  end
  if self.bufnr and vim.api.nvim_buf_is_valid(self.bufnr) then
    pcall(vim.api.nvim_buf_delete, self.bufnr, { force = true })
  end
  self.winid = nil
  self.bufnr = nil
end

M.TABS = TABS

return M
