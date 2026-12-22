---Shared replacement/review details controller for confirm windows.
---Owns the independent read-only list window and review focus transitions;
---text and hit state stay in the confirm window so the exact same data drives
---both local and remote confirms.
local M = {}

local Details = {}
Details.__index = Details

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

local function wrap_display(text, max_width)
  if max_width <= 0 then
    return { text }
  end
  local lines = {}
  local current = {}
  local width = 0
  local chars = vim.fn.strchars(text)
  for i = 0, chars - 1 do
    local ch = vim.fn.strcharpart(text, i, 1)
    local cw = vim.fn.strdisplaywidth(ch)
    if width > 0 and width + cw > max_width then
      lines[#lines + 1] = table.concat(current)
      current = {}
      width = 0
    end
    current[#current + 1] = ch
    width = width + cw
  end
  if #current > 0 then
    lines[#lines + 1] = table.concat(current)
  end
  if #lines == 0 then
    lines[1] = ""
  end
  return lines
end

local function set_buf_lines(bufnr, lines)
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_set_option_value("modifiable", true, { buf = bufnr })
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.api.nvim_set_option_value("modifiable", false, { buf = bufnr })
  end
end

function M.new(opts)
  opts = opts or {}
  local self = setmetatable({
    opts = opts,
    winid = nil,
    bufnr = nil,
    visible = false,
    collapsed = false,
    reviewing = false,
    selected_id = nil,
    last_selected_index = 1,
    pre_review_cursor = nil,
    scroll_offset = 0,
    augroup = nil,
    closed = false,
  }, Details)
  return self
end

function Details:_get_hits()
  if type(self.opts.get_hits) == "function" then
    return self.opts.get_hits() or {}
  end
  return {}
end

local function is_actionable(hit)
  return hit and (hit.status == "active" or hit.status == "restored" or hit.status == "suggested")
end

function Details:_selectable_hits()
  local out = {}
  for _, hit in ipairs(self:_get_hits()) do
    if is_actionable(hit) then
      out[#out + 1] = hit
    end
  end
  return out
end

function Details:get_selected()
  local hits = self:_get_hits()
  if self.selected_id then
    for _, hit in ipairs(hits) do
      if hit.id == self.selected_id then
        return hit
      end
    end
  end
  return nil
end

function Details:get_selected_index()
  local selectable = self:_selectable_hits()
  for index, hit in ipairs(selectable) do
    if hit.id == self.selected_id then
      return index, #selectable
    end
  end
  return 0, #selectable
end

function Details:select_id(id, notify)
  self.selected_id = id
  if notify ~= false and type(self.opts.on_select) == "function" then
    pcall(self.opts.on_select, self:get_selected())
  end
  self:refresh()
end

function Details:select_index(index, notify)
  local selectable = self:_selectable_hits()
  if #selectable == 0 then
    self.selected_id = nil
    return
  end
  index = math.max(1, math.min(#selectable, index))
  self.last_selected_index = index
  self.selected_id = selectable[index].id
  if notify ~= false and type(self.opts.on_select) == "function" then
    pcall(self.opts.on_select, self:get_selected())
  end
  self:refresh()
end

function Details:select_first(notify)
  local selectable = self:_selectable_hits()
  if #selectable == 0 then
    self.selected_id = nil
    return nil
  end
  local index = math.max(1, math.min(#selectable, self.last_selected_index or 1))
  return self:select_index(index, notify)
end

local function section_line(text, width)
  return truncate_display(text, width)
end

function Details:_default_parent_size()
  return math.min(120, math.floor(vim.o.columns * 0.9)),
    math.min(30, math.floor(vim.o.lines * 0.8))
end

function Details:_layout_geometry(desired_lines)
  local def_w, def_h = self:_default_parent_size()
  local max_total_inner = math.max(4, vim.o.lines - 6)
  local body_min = math.max(1, math.ceil(max_total_inner / 2))
  local list_max = math.max(1, max_total_inner - body_min)
  local list_h = math.max(1, math.min(desired_lines or 1, list_max))
  local target_body_h = math.max(body_min, math.min(def_h, max_total_inner - list_h))
  local parent = self.opts.parent_win
  local parent_valid = parent and vim.api.nvim_win_is_valid(parent)
  local cur_w = parent_valid and vim.api.nvim_win_get_width(parent) or def_w
  local cur_h = parent_valid and vim.api.nvim_win_get_height(parent) or target_body_h
  if type(self.opts.resize_parent) == "function"
    and (cur_w ~= def_w or cur_h ~= target_body_h) then
    pcall(self.opts.resize_parent, def_w, target_body_h)
    parent_valid = parent and vim.api.nvim_win_is_valid(parent)
  end
  local main_w = parent_valid and vim.api.nvim_win_get_width(parent) or def_w
  local top, left = 1, 2
  if parent_valid then
    local pos = vim.api.nvim_win_get_position(parent)
    top = pos[1]
    left = pos[2]
  end
  -- NUI's border window extends one row below the content area.
  local row = top + cur_h + 1
  if parent_valid then
    cur_h = vim.api.nvim_win_get_height(parent)
    row = top + cur_h + 1
  end
  row = math.max(0, math.min(row, math.max(0, vim.o.lines - list_h - 2)))
  local col = math.max(0, math.min(left, math.max(0, vim.o.columns - main_w - 2)))
  return {
    row = row,
    col = col,
    width = math.max(12, main_w),
    height = list_h,
  }
end

function Details:_build_lines(width)
  local hits = self:_get_hits()
  local applied = {}
  local suggestions = {}
  for _, hit in ipairs(hits) do
    if hit.kind == "applied" then
      applied[#applied + 1] = hit
    elseif hit.kind == "suggestion" then
      if hit.status ~= "accepted" and hit.status ~= "rejected" then
        suggestions[#suggestions + 1] = hit
      end
    end
  end
  local lines = {}
  local row_map = {}
  if #applied > 0 then
    local active = 0
    for _, hit in ipairs(applied) do
      if hit.status ~= "accepted" then
        active = active + 1
      end
    end
    local header = string.format("已替换 %d 处", active)
    if self.visible then
      header = header .. "  gz 收起"
    end
    lines[#lines + 1] = section_line(header, width)
    row_map[#row_map + 1] = false
  end
  local function add_hit(hit)
    local selected = hit.id == self.selected_id
    local arrow = selected and "› " or "  "
    local status = ""
    if hit.status == "restored" then
      status = "  [已恢复]"
    elseif hit.status == "edited" then
      status = "  [已编辑]"
    elseif hit.status == "stale" then
      status = "  [已失效]"
    end
    if hit.rule_state == "disabled" then
      status = status .. "  [已停用]"
    elseif hit.rule_stale then
      status = status .. "  [规则已变化]"
    end
    local label = hit.kind == "suggestion" and ("S" .. tostring(hit.ordinal)) or tostring(hit.ordinal)
    local origin = hit.origin_label and ("  " .. hit.origin_label) or ""
    local line = string.format("%s%s  %s → %s%s%s", arrow, label, hit.source, hit.target, status, origin)
    row_map[#lines + 1] = hit
    if selected then
      local wrapped = wrap_display(line, width)
      for _, part in ipairs(wrapped) do
        lines[#lines + 1] = part
        row_map[#row_map + 1] = false
      end
      row_map[#row_map] = hit
    else
      lines[#lines + 1] = truncate_display(line, width)
      row_map[#row_map + 1] = hit
    end
  end
  for _, hit in ipairs(applied) do
    if hit.status ~= "accepted" then
      add_hit(hit)
    end
  end
  if #suggestions > 0 then
    lines[#lines + 1] = section_line(string.format("建议 %d 条 · 未应用", #suggestions), width)
    row_map[#row_map + 1] = false
  end
  for _, hit in ipairs(suggestions) do
    add_hit(hit)
  end
  local candidates = type(self.opts.get_candidates) == "function"
    and self.opts.get_candidates() or {}
  local analysis_reason = type(self.opts.get_analysis_reason) == "function"
    and self.opts.get_analysis_reason() or nil
  if type(candidates) == "table" and #candidates > 0 then
    lines[#lines + 1] = section_line(string.format("手改候选 %d 条 · 未保存（gr 预览）", #candidates), width)
    row_map[#row_map + 1] = false
    for index, candidate in ipairs(candidates) do
      local reason = candidate.reason and ("  " .. tostring(candidate.reason)) or ""
      local tag = candidate.kind == "split_analyze" and "[拆分] " or ""
      lines[#lines + 1] = truncate_display(string.format(
        "  C%d  %s%s → %s%s", index, tag, tostring(candidate.source), tostring(candidate.target), reason), width)
      row_map[#row_map + 1] = false
    end
  elseif type(analysis_reason) == "string" and analysis_reason ~= "" then
    lines[#lines + 1] = truncate_display("手改未形成候选：" .. analysis_reason, width)
    row_map[#row_map + 1] = false
  end
  if #lines == 0 then
    lines[1] = "（暂无替换）"
    row_map[1] = false
  end
  self.line_map = row_map
  return lines
end

function Details:_ensure_window(geo)
  if self.closed then
    return false
  end
  if self.winid and vim.api.nvim_win_is_valid(self.winid) then
    return true
  end
  geo = geo or self:_layout_geometry(1)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buf })
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = buf })
  vim.api.nvim_set_option_value("modifiable", false, { buf = buf })
  vim.api.nvim_set_option_value("swapfile", false, { buf = buf })
  local ok, win = pcall(vim.api.nvim_open_win, buf, false, {
    relative = "editor",
    row = geo.row,
    col = geo.col,
    width = geo.width,
    height = geo.height,
    style = "minimal",
    border = "rounded",
    title = " 替换核对 ",
    title_pos = "center",
    focusable = true,
    zindex = 60,
  })
  if not ok then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    return false
  end
  self.winid = win
  self.bufnr = buf
  pcall(function() vim.w[win].s2t_owned_child = true end)
  vim.api.nvim_set_option_value("wrap", false, { win = win })
  vim.api.nvim_set_option_value("winblend", 5, { win = win })
  vim.api.nvim_set_option_value("cursorline", false, { win = win })
  pcall(vim.api.nvim_set_hl, 0, "S2TMemorySelected", { reverse = true, default = true })
  self:_install_keymaps()
  return true
end

function Details:_install_keymaps()
  local buf = self.bufnr
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local function leave(mode)
    self:leave_review(mode)
  end
  local function move(delta)
    local index = self:get_selected_index()
    if index <= 0 then
      index = 1
    end
    self:select_index(index + delta)
  end
  local function no_fill()
    if type(self.opts.on_blocked_action) == "function" then
      pcall(self.opts.on_blocked_action, "fill_blocked")
    else
      require("s2t.ui.notify").info("核对列表中不能填入；请先回正文")
    end
  end
  vim.keymap.set("n", "j", function() move(1) end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "k", function() move(-1) end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "<Down>", function() move(1) end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "<Up>", function() move(-1) end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "<CR>", function() leave("keep") end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "<Esc>", function() leave("restore") end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "q", function() leave("restore") end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "gm", function() leave("keep") end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set({ "n", "i" }, "<C-s>", no_fill, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "r", function()
    local hit = self:get_selected()
    if hit and type(self.opts.on_restore) == "function" then
      pcall(self.opts.on_restore, hit)
    end
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "u", function()
    local hit = self:get_selected()
    if hit and hit.status == "restored" and type(self.opts.on_restore) == "function" then
      pcall(self.opts.on_restore, hit)
    end
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "e", function()
    local hit = self:get_selected()
    if hit and type(self.opts.on_edit) == "function" then
      pcall(self.opts.on_edit, hit)
    end
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "d", function()
    local hit = self:get_selected()
    if hit and type(self.opts.on_disable) == "function" then
      pcall(self.opts.on_disable, hit)
    end
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "gz", function()
    if type(self.opts.on_toggle) == "function" then
      pcall(self.opts.on_toggle)
    end
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "?", function()
    if type(self.opts.on_help) == "function" then
      pcall(self.opts.on_help)
    else
      vim.api.nvim_echo({ {
        "j/k 选择  r 仅本次恢复/撤回  e 正文手改  d 停用规则  Enter 回正文  Esc 恢复进入前位置  ^S 不可填入",
        "Normal",
      } }, false, {})
    end
  end, { buffer = buf, nowait = true, silent = true })
end

function Details:_apply_window_title()
  if not (self.winid and vim.api.nvim_win_is_valid(self.winid)) then
    return
  end
  local index, total = self:get_selected_index()
  local title = " 替换核对 "
  if index > 0 and total > 0 then
    title = string.format(" 替换核对 %d/%d ", index, total)
  end
  pcall(vim.api.nvim_win_set_config, self.winid, { title = title, title_pos = "center" })
end

function Details:refresh()
  if self.closed or self.collapsed then
    return
  end
  local hits = self:_get_hits()
  if #hits == 0 then
    self:hide()
    return
  end
  local def_w, _ = self:_default_parent_size()
  local pre_lines = self:_build_lines(math.max(1, def_w - 2))
  local geo = self:_layout_geometry(#pre_lines)
  local ok = self:_ensure_window(geo)
  if not ok then
    return
  end
  if vim.api.nvim_win_is_valid(self.winid) then
    pcall(vim.api.nvim_win_set_config, self.winid, {
      relative = "editor",
      row = geo.row,
      col = geo.col,
      width = geo.width,
      height = geo.height,
    })
  end
  local width = geo.width - 2
  local lines = self:_build_lines(width)
  set_buf_lines(self.bufnr, lines)
  -- Keep selected line visible by scrolling the list window.
  local selected_line = nil
  for i, hit in ipairs(self.line_map or {}) do
    if hit and hit.id == self.selected_id then
      selected_line = i
      break
    end
  end
  local height = geo.height
  if selected_line then
    if selected_line < (self.scroll_offset or 1) then
      self.scroll_offset = selected_line
    elseif selected_line > self.scroll_offset + height - 1 then
      self.scroll_offset = math.max(1, selected_line - height + 1)
    end
  end
  local max_offset = math.max(1, #lines - height + 1)
  self.scroll_offset = math.max(1, math.min(self.scroll_offset or 1, max_offset))
  if self.scroll_offset > 1 or #lines > height then
    pcall(vim.fn.win_execute, self.winid, string.format("normal! %dGzt", self.scroll_offset))
  else
    pcall(vim.fn.win_execute, self.winid, "normal! ggzt")
  end
  local ns = vim.api.nvim_create_namespace("s2t-memory-details")
  vim.api.nvim_buf_clear_namespace(self.bufnr, ns, 0, -1)
  if selected_line then
    local screen_line = selected_line - self.scroll_offset + 1
    if screen_line >= 1 then
      pcall(vim.api.nvim_buf_set_extmark, self.bufnr, ns, math.min(screen_line - 1, #lines - 1), 0, {
        line_hl_group = "S2TMemorySelected",
      })
    end
  end
  self:_apply_window_title()
end

function Details:show()
  if self.closed then
    return
  end
  self.collapsed = false
  if not self.selected_id and #self:_selectable_hits() > 0 then
    self:select_first(false)
  end
  self.visible = true
  self:refresh()
end

function Details:hide()
  local was_visible = self.visible or self.winid ~= nil
  self.visible = false
  if was_visible and type(self.opts.restore_parent_size) == "function" then
    pcall(self.opts.restore_parent_size)
  end
  if self.winid and vim.api.nvim_win_is_valid(self.winid) then
    if self.reviewing then
      self.reviewing = false
      if type(self.opts.on_leave_review) == "function" then
        pcall(self.opts.on_leave_review, "keep")
      end
    end
    pcall(vim.api.nvim_win_close, self.winid, true)
  end
  self.winid = nil
  self.bufnr = nil
end

function Details:is_open()
  return self.visible and not self.collapsed and self.winid ~= nil
    and vim.api.nvim_win_is_valid(self.winid)
end

function Details:is_collapsed()
  return self.collapsed == true
end

function Details:is_own_window(win)
  return self.winid ~= nil and win == self.winid
end

function Details:toggle()
  if self.collapsed or not self.visible then
    self.collapsed = false
    self:show()
    return true
  end
  self.collapsed = true
  if self.reviewing then
    self.reviewing = false
    if type(self.opts.on_leave_review) == "function" then
      pcall(self.opts.on_leave_review, "keep")
    end
  end
  self:hide()
  self.collapsed = true
  return false
end

function Details:enter_review(hit)
  if self.closed then
    return false
  end
  if self.collapsed then
    self.collapsed = false
    self.visible = true
  end
  if not hit then
    hit = self:get_selected()
  end
  if not hit then
    hit = self:select_first(false)
    hit = self:get_selected()
  end
  if not hit then
    return false
  end
  if self.opts.parent_win and vim.api.nvim_win_is_valid(self.opts.parent_win) then
    self.pre_review_cursor = vim.api.nvim_win_get_cursor(self.opts.parent_win)
  end
  self.visible = true
  self.selected_id = hit.id
  self:refresh()
  if self.winid and vim.api.nvim_win_is_valid(self.winid) then
    self.reviewing = true
    vim.api.nvim_set_current_win(self.winid)
    local index = self:get_selected_index()
    if index <= 0 then
      self:select_index(1)
    else
      self:select_index(index)
    end
    if type(self.opts.on_enter_review) == "function" then
      pcall(self.opts.on_enter_review, self:get_selected())
    end
    return true
  end
  return false
end

function Details:leave_review(mode)
  if not self.reviewing then
    return
  end
  self.reviewing = false
  local selected = self:get_selected()
  local pre = self.pre_review_cursor
  self.pre_review_cursor = nil
  local parent = self.opts.parent_win
  if parent and vim.api.nvim_win_is_valid(parent) then
    vim.api.nvim_set_current_win(parent)
  end
  if type(self.opts.on_leave_review) == "function" then
    pcall(self.opts.on_leave_review, mode, selected, pre)
  end
  self:refresh()
end

function Details:update_layout()
  if not self:is_open() then
    return
  end
  self:refresh()
end

function Details:close()
  self.closed = true
  self.reviewing = false
  if self.winid and vim.api.nvim_win_is_valid(self.winid) then
    pcall(vim.api.nvim_win_close, self.winid, true)
  end
  self.winid = nil
  self.bufnr = nil
  self.visible = false
end

return M
