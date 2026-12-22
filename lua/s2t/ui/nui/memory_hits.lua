---Replacement hit tracking shared by local and remote confirm windows.
---Owns hit/edit state, extmark tracking, list-details binding and the
---per-window review actions. Text reading/writing stays with the caller.
local notify = require("s2t.ui.notify")
local uv = vim.uv or vim.loop

local M = {}

local HITS_NS = vim.api.nvim_create_namespace("s2t-memory-tracking")
local EXCLUDE_NS = vim.api.nvim_create_namespace("s2t-memory-exclude")
local HIGHLIGHT_NS = vim.api.nvim_create_namespace("s2t-memory")
local SUGGEST_NS = vim.api.nvim_create_namespace("s2t-memory-suggestions")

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

local function row_col_to_offset(text, row, col)
  local lines = vim.split(text, "\n", { plain = true })
  if row < 0 or row >= #lines then
    return nil
  end
  local offset = 0
  for i = 1, row do
    offset = offset + #lines[i] + 1
  end
  if col < 0 or col > #lines[row + 1] then
    return nil
  end
  return offset + col
end

M.offset_to_row_col = offset_to_row_col
M.row_col_to_offset = row_col_to_offset

local ORIGIN_LABELS = {
  personal = "个人规则",
  project = "项目词库",
  document = "文档术语",
  session = "会话词表",
  technical = "技术词表",
  dictionary = "词库",
}

local function origin_label(item)
  local kind = item.origin_kind or item.support or item.origin or "personal"
  return ORIGIN_LABELS[kind] or tostring(kind)
end

local function valid_range(range)
  return type(range) == "table" and type(range[1]) == "number" and type(range[2]) == "number"
    and range[1] >= 0 and range[1] <= range[2]
end

local function valid_ref(ref, text)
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
  if not valid_range(ref.display_bytes) then
    return false
  end
  local s, e = ref.display_bytes[1], ref.display_bytes[2]
  return e <= #text and text:sub(s + 1, e) == ref.to
end

local function safe_hl(name, spec)
  pcall(vim.api.nvim_set_hl, 0, name, spec)
end

local Controller = {}
Controller.__index = Controller

function M.new(params)
  local self = setmetatable({
    params = params or {},
    opts = (params or {}).opts or {},
    bufnr = params.bufnr,
    winid = params.winid,
    hits = {},
    excluded = {},
    excluded_seq = 0,
    restored_ids = {},
    candidates = {},
    analysis_reason = nil,
    edit_version = 0,
    last_programmatic_tick = nil,
    analyze_timer = nil,
    last_settled_text = nil,
    closed = false,
    showing_highlight = params.show_highlight ~= false,
    memory_cfg = params.memory_cfg,
    client = params.client,
    selected_hit_id = nil,
  }, Controller)
  self:_build_hits()
  if self.bufnr and vim.api.nvim_buf_is_valid(self.bufnr) then
    self._attached = vim.api.nvim_buf_attach(self.bufnr, false, {
      on_lines = function()
        if self.closed then
          return true
        end
        vim.schedule(function()
          if not self.closed then
            self:on_text_changed()
          end
        end)
      end,
    })
  end
  return self
end

function Controller:_text()
  if type(self.params.get_text) == "function" then
    return self.params.get_text() or ""
  end
  if self.bufnr and vim.api.nvim_buf_is_valid(self.bufnr) then
    return table.concat(vim.api.nvim_buf_get_lines(self.bufnr, 0, -1, false), "\n")
  end
  return ""
end

function Controller:_build_hits()
  local text = self:_text()
  local hits = {}
  local applied_index = 0
  for _, ref in ipairs(type(self.opts.replacements) == "table" and self.opts.replacements or {}) do
    if valid_ref(ref, text) then
      applied_index = applied_index + 1
      hits[#hits + 1] = {
        kind = "applied",
        id = "applied:" .. tostring(ref.occurrence_id),
        ordinal = applied_index,
        ref = vim.deepcopy(ref),
        source = ref.from,
        target = ref.to,
        start_pos = ref.display_bytes[1],
        end_pos = ref.display_bytes[2],
        original_start = ref.display_bytes[1],
        original_end = ref.display_bytes[2],
        status = "active",
        origin_label = "个人规则",
        rule = { id = ref.rule_id, revision = ref.revision },
      }
    end
  end
  local suggestions = self.opts.suggestions_enabled == false and {}
    or (type(self.opts.suggestions) == "table" and self.opts.suggestions or {})
  local suggestion_num = 0
  for _, suggestion in ipairs(suggestions) do
    if type(suggestion) == "table" and type(suggestion.start) == "number"
      and type(suggestion["end"]) == "number" and type(suggestion.source) == "string"
      and type(suggestion.target) == "string" then
      local s, e = suggestion.start, suggestion["end"]
      if s >= 0 and e >= s and e <= #text and text:sub(s + 1, e) == suggestion.source then
        suggestion_num = suggestion_num + 1
        hits[#hits + 1] = {
          kind = "suggestion",
          id = "suggestion:" .. tostring(suggestion_num),
          ordinal = suggestion_num,
          suggestion = suggestion,
          source = suggestion.source,
          target = suggestion.target,
          start_pos = s,
          end_pos = e,
          original_start = s,
          original_end = e,
          status = "suggested",
          origin_label = origin_label(suggestion),
        }
      end
    end
  end
  table.sort(hits, function(a, b)
    if a.start_pos ~= b.start_pos then
      return a.start_pos < b.start_pos
    end
    if a.kind ~= b.kind then
      return a.kind == "applied"
    end
    return a.ordinal < b.ordinal
  end)
  local applied_n, suggestion_n = 0, 0
  for _, hit in ipairs(hits) do
    if hit.kind == "applied" then
      applied_n = applied_n + 1
      hit.ordinal = applied_n
    else
      suggestion_n = suggestion_n + 1
      hit.ordinal = suggestion_n
    end
  end
  self.hits = hits
  self.applied_total = applied_n
  self.suggestion_total = suggestion_n
end

function Controller:get_hits()
  return self.hits
end

function Controller:get_candidates()
  return self.candidates or {}
end

function Controller:get_analysis_reason()
  return self.analysis_reason
end

function Controller:get_text()
  return self:_text()
end

function Controller:set_candidates(candidates, reason)
  self.candidates = type(candidates) == "table" and candidates or {}
  self.analysis_reason = reason
  if self.details then
    self.details:refresh()
  end
end

function Controller:_expected_slice(hit)
  if hit.kind == "applied" and self.restored_ids[hit.id] then
    return hit.source, "restored"
  end
  if hit.kind == "suggestion" then
    return hit.source, "suggested"
  end
  return hit.target, "active"
end

function Controller:_anchor_hits()
  if not (self.bufnr and vim.api.nvim_buf_is_valid(self.bufnr)) then
    return
  end
  vim.api.nvim_buf_clear_namespace(self.bufnr, HITS_NS, 0, -1)
  local text = self:_text()
  for _, hit in ipairs(self.hits) do
    if hit.status ~= "accepted" and hit.status ~= "rejected" and hit.status ~= "stale" then
      local srow, scol = offset_to_row_col(text, hit.start_pos)
      local erow, ecol = offset_to_row_col(text, hit.end_pos)
      local ok1, id1 = pcall(vim.api.nvim_buf_set_extmark, self.bufnr, HITS_NS, srow, scol, {
        right_gravity = true,
        invalidate = false,
      })
      local ok2, id2 = pcall(vim.api.nvim_buf_set_extmark, self.bufnr, HITS_NS, erow, ecol, {
        right_gravity = false,
        invalidate = false,
      })
      if ok1 and ok2 then
        hit._mark_start = id1
        hit._mark_end = id2
      else
        hit._mark_start = nil
        hit._mark_end = nil
      end
    else
      hit._mark_start = nil
      hit._mark_end = nil
    end
  end
end

function Controller:_anchor_exclusions()
  if not (self.bufnr and vim.api.nvim_buf_is_valid(self.bufnr)) then
    return
  end
  vim.api.nvim_buf_clear_namespace(self.bufnr, EXCLUDE_NS, 0, -1)
  local text = self:_text()
  for _, edit in ipairs(self.excluded) do
    if edit.active then
      local srow, scol = offset_to_row_col(text, edit.start_pos)
      local erow, ecol = offset_to_row_col(text, edit.end_pos)
      local ok1, id1 = pcall(vim.api.nvim_buf_set_extmark, self.bufnr, EXCLUDE_NS, srow, scol, {
        right_gravity = true,
        invalidate = false,
      })
      local ok2, id2 = pcall(vim.api.nvim_buf_set_extmark, self.bufnr, EXCLUDE_NS, erow, ecol, {
        right_gravity = false,
        invalidate = false,
      })
      if ok1 and ok2 then
        edit._mark_start = id1
        edit._mark_end = id2
      end
    end
  end
end

function Controller:_resolve_marks()
  if not (self.bufnr and vim.api.nvim_buf_is_valid(self.bufnr)) then
    return
  end
  local text = self:_text()
  for _, hit in ipairs(self.hits) do
    if hit._mark_start and hit._mark_end then
      local ok1, pos1 = pcall(vim.api.nvim_buf_get_extmark_by_id, self.bufnr, HITS_NS, hit._mark_start, {})
      local ok2, pos2 = pcall(vim.api.nvim_buf_get_extmark_by_id, self.bufnr, HITS_NS, hit._mark_end, {})
      if ok1 and ok2 and type(pos1) == "table" and pos1[1] and type(pos2) == "table" and pos2[1] then
        local s = row_col_to_offset(text, pos1[1], pos1[2])
        local e = row_col_to_offset(text, pos2[1], pos2[2])
        if s and e and s <= e then
          hit.start_pos = s
          hit.end_pos = e
        end
      end
    end
    if hit.status ~= "accepted" and hit.status ~= "rejected" then
      local expected, active_status = self:_expected_slice(hit)
      local slice = text:sub(hit.start_pos + 1, hit.end_pos)
      if slice == expected and hit.end_pos - hit.start_pos == #expected then
        if self.restored_ids[hit.id] then
          hit.status = "restored"
        elseif hit.kind == "suggestion" then
          hit.status = "suggested"
        else
          hit.status = "active"
        end
      else
        local canceled_restore = false
        if self.restored_ids[hit.id] then
          self.restored_ids[hit.id] = nil
          canceled_restore = true
          if type(self.params.on_restore_once) == "function" then
            pcall(self.params.on_restore_once, hit, false, true)
          end
        end
        if hit.kind == "suggestion" then
          if hit.status ~= "stale" then
            hit.status = "stale"
            if hit.suggestion then
              hit.suggestion.stale = true
            end
          end
        elseif canceled_restore and slice == hit.target
          and hit.end_pos - hit.start_pos == #hit.target then
          -- Native undo of a one-shot restore returns to the applied target.
          hit.status = "active"
        else
          if hit.kind == "applied" and hit.status ~= "edited" and not self._edited_hint_shown then
            self._edited_hint_shown = true
            vim.schedule(function()
              notify.info("命中已被手改：手改会影响规则；若只想本次恢复原词，请先撤销编辑再按 r（仅本次恢复）")
            end)
          end
          hit.status = "edited"
        end
      end
    end
  end
  self:_resolve_exclusions(text)
end

function Controller:_resolve_exclusions(text)
  if type(text) ~= "string" then
    text = self:_text()
  end
  for _, edit in ipairs(self.excluded) do
    if edit.active and edit._mark_start and edit._mark_end then
      local ok1, pos1 = pcall(vim.api.nvim_buf_get_extmark_by_id, self.bufnr, EXCLUDE_NS, edit._mark_start, {})
      local ok2, pos2 = pcall(vim.api.nvim_buf_get_extmark_by_id, self.bufnr, EXCLUDE_NS, edit._mark_end, {})
      if ok1 and ok2 and type(pos1) == "table" and pos1[1] and type(pos2) == "table" and pos2[1] then
        local s = row_col_to_offset(text, pos1[1], pos1[2])
        local e = row_col_to_offset(text, pos2[1], pos2[2])
        if s and e and s <= e then
          edit.start_pos = s
          edit.end_pos = e
        end
      end
      local slice = text:sub(edit.start_pos + 1, edit.end_pos)
      edit.valid = (slice == edit.replacement and edit.end_pos - edit.start_pos == #edit.replacement)
    end
  end
  local invalid = false
  for _, edit in ipairs(self.excluded) do
    if edit.active and edit.valid == false then
      invalid = true
      break
    end
  end
  self.invalid_exclusions = invalid
end

function Controller:_render_visuals()
  if not (self.bufnr and vim.api.nvim_buf_is_valid(self.bufnr)) then
    return
  end
  local text = self:_text()
  safe_hl("S2TMemoryChanged", { link = "DiffAdd", default = true })
  safe_hl("S2TMemoryRestored", { link = "DiffDelete", default = true })
  safe_hl("S2TMemorySelectedLine", { link = "Visual", default = true })
  safe_hl("S2TSuggestion", { link = "Underlined", default = true })

  vim.api.nvim_buf_clear_namespace(self.bufnr, HIGHLIGHT_NS, 0, -1)
  vim.api.nvim_buf_clear_namespace(self.bufnr, SUGGEST_NS, 0, -1)

  if self.showing_highlight then
    for _, hit in ipairs(self.hits) do
      if hit.kind == "applied" and hit.status ~= "accepted" and hit.status ~= "stale" then
        if hit.end_pos <= #text and hit.start_pos >= 0 and hit.end_pos >= hit.start_pos then
          local srow, scol = offset_to_row_col(text, hit.start_pos)
          local erow, ecol = offset_to_row_col(text, hit.end_pos)
          if srow == erow then
            local group = hit.status == "restored" and "S2TMemoryRestored" or "S2TMemoryChanged"
            local ok, mark_id = pcall(vim.api.nvim_buf_set_extmark, self.bufnr, HIGHLIGHT_NS, srow, scol, {
              end_row = srow,
              end_col = ecol,
              hl_group = group,
              virt_text = { { "[" .. tostring(hit.ordinal) .. "]", "Comment" } },
              virt_text_pos = "inline",
            })
            hit._highlight_mark = ok and mark_id or nil
          else
            hit._highlight_mark = nil
          end
        end
      end
    end
  end
  -- Suggestions switch is independent from the replacement highlight switch.
  if self.opts.suggestions_enabled ~= false then
    for _, hit in ipairs(self.hits) do
      if hit.kind == "suggestion" and hit.status == "suggested" then
        if hit.end_pos <= #text and hit.start_pos >= 0 and hit.end_pos >= hit.start_pos then
          local srow, scol = offset_to_row_col(text, hit.start_pos)
          local erow, ecol = offset_to_row_col(text, hit.end_pos)
          if srow == erow then
            pcall(vim.api.nvim_buf_set_extmark, self.bufnr, SUGGEST_NS, srow, scol, {
              end_row = srow,
              end_col = ecol,
              hl_group = "S2TSuggestion",
              virt_text = { { "S" .. tostring(hit.ordinal) .. " ", "Comment" } },
              virt_text_pos = "inline",
            })
          end
        end
      end
    end
  end
  -- Selected line highlight in the body.
  if self.selected_hit_id then
    for _, hit in ipairs(self.hits) do
      if hit.id == self.selected_hit_id and hit.start_pos <= #text then
        local row, col = offset_to_row_col(text, hit.start_pos)
        pcall(vim.api.nvim_buf_set_extmark, self.bufnr, HIGHLIGHT_NS, row, 0, {
          line_hl_group = "S2TMemorySelectedLine",
          virt_text = { { "›", "Comment" } },
          virt_text_pos = "overlay",
        })
        break
      end
    end
  end
end

function Controller:refresh()
  if self.closed then
    return
  end
  self:_render_visuals()
  if self.details then
    self.details:refresh()
  end
end

function Controller:sync_excluded()
  if type(self.params.on_excluded_edits) == "function" then
    local list = self:get_excluded_edits()
    pcall(self.params.on_excluded_edits, list, self.invalid_exclusions == true)
  end
end

function Controller:has_invalid_exclusions()
  return self.invalid_exclusions == true
end

function Controller:get_excluded_edits()
  self:_resolve_marks()
  local out = {}
  for _, edit in ipairs(self.excluded) do
    if edit.active and edit.valid ~= false then
      out[#out + 1] = {
        start_pos = edit.start_pos,
        end_pos = edit.end_pos,
        replacement = edit.replacement,
        original = edit.original,
      }
    end
  end
  return out
end

function Controller:add_excluded_edit(start_pos, end_pos, replacement, original, opts)
  if self.closed then
    return nil
  end
  self.excluded_seq = self.excluded_seq + 1
  local edit = {
    seq = self.excluded_seq,
    start_pos = start_pos,
    end_pos = end_pos,
    replacement = replacement,
    original = original,
    active = true,
    valid = true,
    format_id = opts and opts.format_id or nil,
  }
  self.excluded[#self.excluded + 1] = edit
  self:_anchor_exclusions()
  self:sync_excluded()
  return edit
end

function Controller:remove_format_exclusions(format_id)
  for _, edit in ipairs(self.excluded) do
    if edit.format_id == format_id then
      edit.active = false
    end
  end
  self:_anchor_exclusions()
  self:sync_excluded()
end

---Apply a programmatic replacement and shift hit/exclusion models. The caller
---handles the special hit status changes (restored/suggestion accepted).
function Controller:replace_range(start_pos, end_pos, replacement, keep_text)
  local text = self:_text()
  local before = text:sub(1, start_pos) .. replacement .. text:sub(end_pos + 1)
  local srow, scol = offset_to_row_col(text, start_pos)
  local erow, ecol = offset_to_row_col(text, end_pos)
  local ok, err = pcall(vim.api.nvim_buf_set_text, self.bufnr, srow, scol, erow, ecol,
    vim.split(replacement, "\n", { plain = true }))
  if not ok then
    return false, err
  end
  self.last_programmatic_tick = vim.api.nvim_buf_get_changedtick(self.bufnr)
  if keep_text ~= true then
    -- Track changes analytically for hits not replaced by the caller yet.
    local delta = #replacement - (end_pos - start_pos)
    for _, hit in ipairs(self.hits) do
      if hit.status ~= "accepted" and hit.status ~= "rejected" and hit.kind ~= "suggestion" then
        if hit.start_pos >= end_pos and hit.id ~= self._replacing_hit_id then
          hit.start_pos = hit.start_pos + delta
          hit.end_pos = hit.end_pos + delta
        elseif hit.end_pos <= start_pos then
          -- unchanged
        elseif not self._replacing_hit_id or hit.id ~= self._replacing_hit_id then
          hit.status = "edited"
        end
      elseif hit.kind == "suggestion" and hit.status == "suggested" then
        if hit.start_pos >= end_pos then
          hit.start_pos = hit.start_pos + delta
          hit.end_pos = hit.end_pos + delta
        elseif hit.end_pos > start_pos then
          hit.status = "stale"
        end
      end
    end
  end
  return true, before
end

function Controller:reanchor()
  self:_resolve_exclusions()
  self:_anchor_hits()
  self:_anchor_exclusions()
end

function Controller:_selectable()
  local out = {}
  for _, hit in ipairs(self.hits) do
    if hit.status == "active" or hit.status == "restored" or hit.status == "suggested" then
      out[#out + 1] = hit
    end
  end
  return out
end

function Controller:cursor_offset()
  if not (self.winid and vim.api.nvim_win_is_valid(self.winid)) then
    return nil
  end
  local cursor = vim.api.nvim_win_get_cursor(self.winid)
  local text = self:_text()
  local row, col = cursor[1] - 1, cursor[2]
  return row_col_to_offset(text, row, col)
end

function Controller:hit_at_cursor()
  local offset = self:cursor_offset()
  if not offset then
    return nil
  end
  local best = nil
  for _, hit in ipairs(self:_selectable()) do
    if offset >= hit.start_pos and offset < hit.end_pos then
      if not best or hit.start_pos > best.start_pos then
        best = hit
      end
    end
  end
  if not best then
    for _, hit in ipairs(self:_selectable()) do
      if offset == hit.end_pos then
        best = hit
        break
      end
    end
  end
  return best
end

function Controller:set_selected_hit(hit)
  self.selected_hit_id = hit and hit.id or nil
  self:_render_visuals()
end

function Controller:update_selected_cursor(hit)
  if not hit then
    return
  end
  local text = self:_text()
  if hit.start_pos <= #text and self.winid and vim.api.nvim_win_is_valid(self.winid) then
    local row, col = offset_to_row_col(text, hit.start_pos)
    pcall(vim.api.nvim_win_set_cursor, self.winid, { row + 1, col })
  end
end

function Controller:get_selected()
  if self.details then
    return self.details:get_selected()
  end
  return nil
end

function Controller:focus_body()
  if self.winid and vim.api.nvim_win_is_valid(self.winid) then
    vim.api.nvim_set_current_win(self.winid)
  end
end

function Controller:_can_edit()
  if type(self.params.can_edit) == "function" then
    return self.params.can_edit() == true
  end
  return true
end

function Controller:enter_review()
  if self.closed or not self.details then
    return false
  end
  if self.details:is_collapsed() or not self.details:is_open() then
    if #self.hits == 0 then
      notify.info("没有可核对的替换")
      return false
    end
    self.details:show()
  end
  local hit = self:hit_at_cursor() or self.details:get_selected()
  if not hit then
    hit = self.details:select_first(false)
    hit = self.details:get_selected()
  end
  if not hit then
    notify.info("没有可核对的替换")
    return false
  end
  self.params.pre_review_cursor = self.winid and vim.api.nvim_win_is_valid(self.winid)
    and vim.api.nvim_win_get_cursor(self.winid) or nil
  return self.details:enter_review(hit)
end

function Controller:_restore_hit(hit)
  if not self:_can_edit() then
    notify.warn("发送进行中，不能修改正文")
    return false
  end
  if not hit or hit.kind ~= "applied" then
    notify.info("仅已应用的自动替换支持仅本次恢复")
    return false
  end
  if hit.status == "edited" then
    notify.warn("该处已被编辑或无法定位，旧的恢复操作已禁用")
    return false
  end
  local text = self:_text()
  local start_pos, end_pos = hit.start_pos, hit.end_pos
  if hit.status == "restored" then
    if text:sub(start_pos + 1, end_pos) ~= hit.source then
      notify.warn("该处已变化，无法撤回恢复")
      return false
    end
    local ok, err = self:replace_range(start_pos, end_pos, hit.target)
    if not ok then
      notify.warn("撤回恢复失败：" .. tostring(err))
      return false
    end
    self.restored_ids[hit.id] = nil
    hit.end_pos = start_pos + #hit.target
    hit.status = "active"
    if type(self.params.on_restore_once) == "function" then
      pcall(self.params.on_restore_once, hit, false)
    end
    self:reanchor()
    self:refresh()
    notify.info("已撤回本次恢复")
    return true
  end
  if hit.status ~= "active" then
    notify.warn("该处当前不可恢复（" .. tostring(hit.status) .. "）")
    return false
  end
  if text:sub(start_pos + 1, end_pos) ~= hit.target then
    hit.status = "edited"
    self:refresh()
    notify.warn("该处已被编辑（正文已变化），旧的恢复操作已禁用")
    return false
  end
  if type(self.params.on_restore_once) == "function" then
    local ok_restore = self.params.on_restore_once(hit, true)
    if ok_restore == false then
      notify.warn("无法仅本次恢复：当前位置与记录不符")
      return false
    end
  end
  local ok, err = self:replace_range(start_pos, end_pos, hit.source)
  if not ok then
    notify.warn("恢复失败：" .. tostring(err))
    return false
  end
  self.restored_ids[hit.id] = true
  hit.end_pos = start_pos + #hit.source
  hit.status = "restored"
  self:reanchor()
  self:refresh()
  notify.info("已仅本次恢复（按 r 可撤回）")
  return true
end

function Controller:restore_selected()
  local hit = self:get_selected() or self:hit_at_cursor()
  return self:_restore_hit(hit)
end

function Controller:restore_at_cursor()
  return self:_restore_hit(self:hit_at_cursor())
end

function Controller:_select_hit_range(hit)
  if not (self.winid and vim.api.nvim_win_is_valid(self.winid)) then
    return
  end
  local text = self:_text()
  local srow, scol = offset_to_row_col(text, hit.start_pos)
  local erow, ecol = offset_to_row_col(text, math.max(hit.start_pos, hit.end_pos - 1))
  pcall(vim.api.nvim_win_set_cursor, self.winid, { srow + 1, scol })
  -- Enter visual selection over the hit range for a normal manual edit.
  pcall(vim.cmd, "normal! v")
  pcall(vim.api.nvim_win_set_cursor, self.winid, { erow + 1, math.max(0, ecol) })
end

function Controller:edit_selected()
  local hit = self:get_selected() or self:hit_at_cursor()
  if not hit or hit.status == "edited" then
    notify.info("没有可手改的命中")
    return false
  end
  if not self:_can_edit() then
    notify.warn("发送进行中，不能修改正文")
    return false
  end
  if self.details and self.details:is_open() then
    self.details:leave_review("keep")
  end
  self:_select_hit_range(hit)
  notify.info("已选中该词，按 i 修改（透明手改）")
  return true
end

local function rule_changed(rule, hit)
  if type(rule) ~= "table" then
    return "missing"
  end
  if hit.rule and rule.revision ~= hit.rule.revision then
    return "revision"
  end
  if rule.state == "disabled" or rule.state == "rejected" or rule.state == "deleted" then
    return "state"
  end
  return nil
end

function Controller:offer_disable(hit)
  if self.closed then
    return
  end
  if not self:_can_edit() then
    notify.warn("发送进行中，不能停用规则")
    return
  end
  if not hit or hit.kind ~= "applied" then
    notify.info("仅已应用的个人规则支持停用")
    return
  end
  if hit.status == "edited" then
    notify.warn("该处已被编辑或无法定位，旧的停用操作已禁用")
    return
  end
  if hit.rule_state == "disabled" then
    notify.info("该规则已停用")
    return
  end
  local cfg = self.memory_cfg
  local client = self.client or require("s2t.memory.client")
  local rule_id = hit.rule and hit.rule.id
  if type(rule_id) ~= "string" or rule_id == "" then
    notify.warn("缺少规则 ID，无法停用")
    return
  end
  local function find_rule(res)
    for _, rule in ipairs(type(res) == "table" and res.rules or {}) do
      if rule.id == rule_id then
        return rule
      end
    end
    return nil
  end
  client.memory(cfg or {}, { "list" }, function(ok, err, res)
    if self.closed then
      return
    end
    if not ok then
      notify.warn("读取规则失败：" .. tostring(err and err.code or "unknown_error"))
      return
    end
    local rule = find_rule(res)
    local change = rule_changed(rule, hit)
    if change then
      hit.rule_stale = true
      self:refresh()
      notify.warn("规则已变化（" .. tostring(change) .. "），请复核后再操作")
      return
    end
    local text = self:_text()
    local unchanged = text:sub(hit.start_pos + 1, hit.end_pos) == hit.target
    local prompt = string.format(
      "停用规则 %s → %s（ID %s，rev %s）？停用立即生效，取消本次发送不会撤销；当前正文%s。",
      tostring(rule.source), tostring(rule.target), tostring(rule.id), tostring(rule.revision),
      unchanged and "不变" or "已编辑")
    vim.ui.select({ "取消", "确认停用规则" }, { prompt = prompt }, function(choice)
      if self.closed or choice ~= "确认停用规则" then
        return
      end
      -- Re-read immediately before writing to narrow the version window.
      client.memory(cfg or {}, { "list" }, function(ok2, err2, res2)
        if self.closed then
          return
        end
        if not ok2 then
          notify.warn("复核规则失败：" .. tostring(err2 and err2.code or "unknown_error"))
          return
        end
        local fresh = find_rule(res2)
        local change2 = rule_changed(fresh, hit)
        if change2 then
          hit.rule_stale = true
          self:refresh()
          notify.warn("规则在确认前后已变化（" .. tostring(change2) .. "），已停止，请复核")
          return
        end
        client.memory(cfg or {}, { "disable", rule_id }, function(ok3, err3)
          if self.closed then
            return
          end
          if not ok3 then
            local code = tostring(err3 and err3.code or "unknown_error")
            if code == "timeout" or code == "cancelled" or code == "invalid_response"
              or code == "cli_unavailable" or code == "cli_failed" then
              notify.warn("停用结果未知（" .. code .. "），请到记忆管理复核；本次不自动重试")
            else
              notify.warn("停用失败：" .. code)
            end
            return
          end
          hit.rule_state = "disabled"
          self:refresh()
          notify.info("已停用规则（立即生效，取消本次发送不会撤销）")
        end)
      end)
    end)
  end)
end

-- ---------------------------------------------------------------------------
-- suggestions / format
-- ---------------------------------------------------------------------------

function Controller:_apply_raw_replacement(start_pos, end_pos, replacement, hit)
  local original = self:_text():sub(start_pos + 1, end_pos)
  self._replacing_hit_id = hit and hit.id or nil
  local ok, err = self:replace_range(start_pos, end_pos, replacement)
  self._replacing_hit_id = nil
  if not ok then
    return nil, err
  end
  if hit then
    hit.end_pos = start_pos + #replacement
    hit.start_pos = start_pos
  end
  return original
end

function Controller:apply_suggestion(hit, replacement)
  if not hit then
    return false
  end
  if not self:_can_edit() then
    notify.warn("发送进行中，不能修改正文")
    return false
  end
  local text = self:_text()
  if hit.end_pos > #text or text:sub(hit.start_pos + 1, hit.end_pos) ~= hit.source then
    notify.warn("建议已失效（正文已变化），已忽略")
    hit.status = "stale"
    if hit.suggestion then
      hit.suggestion.stale = true
    end
    self:refresh()
    return false
  end
  local target = replacement or hit.target
  local orig_start, orig_end = hit.start_pos, hit.end_pos
  local original = self:_apply_raw_replacement(orig_start, orig_end, target, hit)
  if original == nil then
    notify.warn("应用建议失败")
    return false
  end
  hit.status = "accepted"
  if hit.suggestion then
    hit.suggestion.applied = true
  end
  self:reanchor()
  self:add_excluded_edit(orig_start, orig_start + #target, target, original)
  self:refresh()
  return true, original, orig_start, orig_end
end

function Controller:reject_suggestion(hit)
  if not hit then
    return false
  end
  if not self:_can_edit() then
    notify.warn("发送进行中，不能修改建议状态")
    return false
  end
  hit.status = "rejected"
  if hit.suggestion then
    hit.suggestion.applied = true
  end
  self:refresh()
  return true
end

function Controller:active_suggestions()
  local out = {}
  for _, hit in ipairs(self.hits) do
    if hit.kind == "suggestion" and hit.status == "suggested" then
      out[#out + 1] = hit
    end
  end
  return out
end

function Controller:has_hits()
  for _, hit in ipairs(self.hits) do
    if hit.status ~= "accepted" and hit.status ~= "rejected" then
      return true
    end
  end
  return false
end

-- ---------------------------------------------------------------------------
-- text/edit lifecycle
-- ---------------------------------------------------------------------------

function Controller:_cancel_analyze_timer()
  if self.analyze_timer then
    local timer = self.analyze_timer
    self.analyze_timer = nil
    pcall(function()
      if not timer:is_closing() then
        timer:stop()
        timer:close()
      end
    end)
  end
end

function Controller:on_text_changed()
  if self.closed then
    return
  end
  local tick = self.bufnr and vim.api.nvim_buf_is_valid(self.bufnr)
    and vim.api.nvim_buf_get_changedtick(self.bufnr) or nil
  if tick ~= nil and self.last_programmatic_tick ~= nil and tick == self.last_programmatic_tick then
    return
  end
  self:_resolve_marks()
  self:refresh()
  self:sync_excluded()
  if type(self.params.on_edit_settled) ~= "function" then
    return
  end
  self.edit_version = self.edit_version + 1
  local version = self.edit_version
  self:_cancel_analyze_timer()
  local delay = tonumber(self.params.edit_debounce_ms or
    (type(self.memory_cfg) == "table" and self.memory_cfg.edit_debounce_ms) or 300)
  if delay <= 0 then
    delay = 300
  end
  local timer = uv.new_timer()
  self.analyze_timer = timer
  timer:start(delay, 0, function()
    vim.schedule(function()
      if self.analyze_timer == timer then
        self.analyze_timer = nil
      end
      pcall(function()
        if not timer:is_closing() then
          timer:close()
        end
      end)
      if self.closed or version ~= self.edit_version then
        return
      end
      local text = self:_text()
      if self.last_settled_text == text then
        return
      end
      self.last_settled_text = text
      pcall(self.params.on_edit_settled, text, version)
    end)
  end)
end

function Controller:flush_edit_analysis()
  if self.closed or type(self.params.on_edit_settled) ~= "function" then
    return
  end
  self:_cancel_analyze_timer()
  self.edit_version = self.edit_version + 1
  local text = self:_text()
  self.last_settled_text = text
  pcall(self.params.on_edit_settled, text, self.edit_version)
end

-- ---------------------------------------------------------------------------
-- preview request (U3)
-- ---------------------------------------------------------------------------

function Controller:request_preview()
  if self.closed then
    return
  end
  if not self:_can_edit() then
    notify.warn("发送进行中，不能修改规则")
    return
  end
  local reason = self.analysis_reason
  if #self.candidates == 0 then
    if reason and reason ~= "" then
      notify.info("暂无可保存规则的手改：" .. self:_reason_text(reason))
    else
      notify.info("暂无可保存规则的手改（需要可识别的词对）")
    end
    return
  end
  if type(self.opts.on_preview_request) == "function" then
    pcall(self.opts.on_preview_request, {
      candidates = vim.deepcopy(self.candidates),
      reason = reason,
      text = self:_text(),
    })
    return
  end
  notify.info("规则预览不可用")
end

function Controller:_reason_text(reason)
  local labels = {
    single_grapheme = "单字不生成规则",
    no_candidate = "没有可识别的词对",
    ambiguous_alignment = "对齐存在歧义",
    protected_number = "数字受保护",
    protected_negation = "否定词受保护",
    protected_parameter = "参数受保护",
    protected_path = "路径受保护",
    protected_url = "URL 受保护",
    protected_command = "命令受保护",
    protected_secret = "密钥样式受保护",
    protected_code = "代码受保护",
    protected_email = "邮箱受保护",
    restore_stale = "恢复位置已变化",
    restore_overlap = "恢复区域重叠",
    restore_ref_missing = "恢复引用缺失",
    restore_ref_mismatch = "恢复引用不一致",
    saved_edit_unlocatable = "已保存手改无法唯一定位",
    saved_edit_stale = "已保存手改位置已变化",
    overlap_unavailable = "编辑重叠无法无损还原",
    exclusion_unavailable = "工具改动与手改重叠，无法无损还原",
    save_result_unknown = "规则写入结果未知，已跳过该阶段学习",
  }
  return labels[reason] or tostring(reason)
end

function Controller:help_text()
  local parts = {
    "Enter: 粘贴/提交", "C-s: 填入/粘贴", "gm: 核对替换", "gz: 展开/收起列表",
    "r: 仅本次恢复/撤回", "gr: 手改规则预览", "gs: 建议", "gf: 智能排版", "gu: 撤销排版",
    "核对: j/k 选择  r 恢复/撤回  e 正文手改  d 停用规则  Enter 回正文  Esc 恢复进入前位置  C-s 不填入",
    "y: 复制", "p: 润色", "?: 帮助", "q: 取消",
  }
  return table.concat(parts, " | ")
end

function Controller:_help_echo()
  vim.api.nvim_echo({ { self:help_text(), "Normal" } }, false, {})
end

function Controller:attach_details(details)
  self.details = details
end

function Controller:close()
  self.closed = true
  self:_cancel_analyze_timer()
end

return M
