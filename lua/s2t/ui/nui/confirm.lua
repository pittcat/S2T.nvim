local Popup = require("nui.popup")
local event = require("nui.utils.autocmd").event

local notify = require("s2t.ui.notify")
local uv = vim.uv or vim.loop

local M = {}

local suggestion_ns = vim.api.nvim_create_namespace("s2t-memory-suggestions")

local function get_buf_text(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  return table.concat(lines, "\n")
end

local function set_buf_text(bufnr, text)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, vim.split(text or "", "\n", { plain = true }))
end

local STATE_LABELS = {
  pending = "待确认",
  sending = "发送中",
  filled = "已填入",
  submitted = "已提交",
  accepted = "已受理待核对",
  unknown = "结果未知",
  failed = "失败",
}

local function normalize_actions(raw)
  if type(raw) ~= "table" then
    return nil
  end
  local out = { fill = false, submit = false }
  for k, v in pairs(raw) do
    if type(k) == "number" and type(v) == "string" then
      if v == "fill" or v == "submit" then
        out[v] = true
      end
    elseif (k == "fill" or k == "submit") and v == true then
      out[k] = true
    end
  end
  return out
end

local function target_action_info(target)
  if type(target) == "table" then
    local norm = normalize_actions(target.actions)
    if norm then
      if not norm.fill and not norm.submit then
        local reason = target.capability_reason
          or target.blocked_reason
          or target.reason
          or "no_verified_action"
        return norm, reason
      end
      return norm, nil
    end
  end
  -- Legacy targets without a capability table keep the original both-actions
  -- behavior; Hub/introspection paths always populate actions explicitly.
  return { fill = true, submit = true }, nil
end

local function target_action_allowed(target, action)
  local actions, reason = target_action_info(target)
  return actions[action] == true, reason
end

local function short_session(value)
  if type(value) ~= "string" or value == "" then
    return ""
  end
  local compact = value:gsub("[^%w]", "")
  if #compact > 8 then
    return compact:sub(1, 8)
  end
  return compact
end

local function stop_timer(timer)
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

local function sanitize_text(value)
  if type(value) ~= "string" then
    return ""
  end
  local cleaned = value:gsub("[%c]", " "):gsub("%s+", " ")
  return vim.trim(cleaned)
end

local function target_source(target)
  if type(target) ~= "table" then
    return "cmux"
  end
  if target.source == "tmux" or target.source == "ssh" then
    return target.source
  end
  if type(target.location) == "table" and target.location.type == "tmux" then
    return target.host and "ssh" or "tmux"
  end
  return "cmux"
end

local function target_identity_key(target)
  if type(target) ~= "table" then
    return "?"
  end
  local source = target_source(target)
  if source == "cmux" then
    return table.concat({
      "cmux", tostring(target.workspace_id or ""), tostring(target.surface_id or ""),
      tostring(target.session_id or ""), tostring(target.agent or target.kind or ""),
      tostring(target.generation or ""),
    }, "|")
  end
  local loc = type(target.location) == "table" and target.location or {}
  return table.concat({
    source, tostring(target.host or "local"), tostring(loc.socket or ""),
    tostring(loc.server_pid or ""), tostring(loc.server_start or ""),
    tostring(loc.pane_id or target.pane_id or ""), tostring(target.session_id or ""),
    tostring(target.agent or target.kind or ""), tostring(target.generation or ""),
  }, "|")
end

---@param opts table
function M.open(opts)
  opts = opts or {}

  local remote = opts.remote
  if remote then
    return M._open_remote(opts, remote)
  end

  -- Local mode: preserve the original behavior and keymaps exactly.
  local title = opts.title or " Result "
  local initial = opts.text or ""

  local width = math.min(120, math.floor(vim.o.columns * 0.9))
  local height = math.min(30, math.floor(vim.o.lines * 0.8))

  local popup = Popup({
    relative = "editor",
    position = "50%",
    size = { width = width, height = height },
    border = {
      style = "rounded",
      text = { top = " " .. title .. " ", top_align = "center" },
    },
    enter = opts.enter == true,
    focusable = true,
    win_options = { winblend = 5, wrap = true, linebreak = true, breakindent = true },
  })

  popup:mount()

  vim.api.nvim_set_option_value("buftype", "nofile", { buf = popup.bufnr })
  vim.api.nvim_set_option_value("swapfile", false, { buf = popup.bufnr })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = popup.bufnr })
  vim.api.nvim_set_option_value("modifiable", true, { buf = popup.bufnr })

  set_buf_text(popup.bufnr, initial)

  local closed = false

  local function close(reason)
    if closed then
      return
    end
    closed = true
    if popup and popup.winid and vim.api.nvim_win_is_valid(popup.winid) then
      popup:unmount()
    end
    if opts.on_close then
      pcall(opts.on_close, reason or "close")
    end
  end

  local function accept()
    local text = get_buf_text(popup.bufnr)
    close("accept")
    vim.schedule(function()
      if opts.on_accept then
        opts.on_accept(text)
      end
    end)
  end

  local function cancel()
    close("cancel")
    vim.schedule(function()
      if opts.on_cancel then
        opts.on_cancel()
      end
    end)
  end

  local function copy()
    vim.fn.setreg("+", get_buf_text(popup.bufnr))
    notify.info("Copied to clipboard")
  end

  local function polish()
    local text = get_buf_text(popup.bufnr)
    close("polish")
    vim.schedule(function()
      if opts.on_polish then
        opts.on_polish(text)
      end
    end)
  end

  -- Read-only memory suggestions (adapter-mapped display offsets) and the
  -- optional smart-format preview. Suggestions never change text on their
  -- own; the user picks an action explicitly via `gs`.
  local suggestions = {}
  if type(opts.suggestions) == "table" then
    for index, item in ipairs(opts.suggestions) do
      if type(item) == "table" and type(item.start) == "number" and type(item["end"]) == "number"
        and type(item.source) == "string" and type(item.target) == "string" then
        local copy = vim.tbl_extend("force", { index = index }, item)
        suggestions[#suggestions + 1] = copy
      end
    end
  end
  local format_stack = {}
  local formatting = false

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

  local function render_suggestions()
    if closed or not popup.bufnr or not vim.api.nvim_buf_is_valid(popup.bufnr) then
      return
    end
    pcall(vim.api.nvim_set_hl, 0, "S2TSuggestion", { link = "Underlined", default = true })
    vim.api.nvim_buf_clear_namespace(popup.bufnr, suggestion_ns, 0, -1)
    local text = get_buf_text(popup.bufnr)
    for position, suggestion in ipairs(suggestions) do
      if not suggestion.applied and not suggestion.stale then
        if suggestion["end"] <= #text
          and text:sub(suggestion.start + 1, suggestion["end"]) == suggestion.source then
          local srow, scol = offset_to_row_col(text, suggestion.start)
          local erow, ecol = offset_to_row_col(text, suggestion["end"])
          if srow == erow then
            pcall(vim.api.nvim_buf_set_extmark, popup.bufnr, suggestion_ns, srow, scol, {
              end_row = erow,
              end_col = ecol,
              hl_group = "S2TSuggestion",
              virt_text = {
                { string.format(" ⇐ 建议: %s（gs 处理 #%d）", suggestion.target, position), "Comment" },
              },
              virt_text_pos = "eol",
            })
          end
        else
          suggestion.stale = true
        end
      end
    end
  end

  local function shift_suggestions(from_offset, delta)
    if delta == 0 then
      return
    end
    for _, suggestion in ipairs(suggestions) do
      if not suggestion.applied then
        if suggestion.start >= from_offset then
          suggestion.start = math.max(0, suggestion.start + delta)
          suggestion["end"] = math.max(suggestion.start, suggestion["end"] + delta)
        elseif suggestion["end"] > from_offset then
          suggestion.stale = true
        end
      end
    end
  end

  local function apply_replacement(start_pos, end_pos, replacement)
    local text = get_buf_text(popup.bufnr)
    local original = text:sub(start_pos + 1, end_pos)
    text = text:sub(1, start_pos) .. replacement .. text:sub(end_pos + 1)
    set_buf_text(popup.bufnr, text)
    shift_suggestions(end_pos, #replacement - (end_pos - start_pos))
    return original
  end

  local function apply_suggestion(suggestion, action)
    if closed or suggestion.applied then
      return
    end
    local text = get_buf_text(popup.bufnr)
    if suggestion["end"] > #text
      or text:sub(suggestion.start + 1, suggestion["end"]) ~= suggestion.source then
      notify.warn("建议已失效（正文已变化），已忽略")
      suggestion.stale = true
      render_suggestions()
      return
    end
    local original = apply_replacement(suggestion.start, suggestion["end"], suggestion.target)
    suggestion.applied = true
    render_suggestions()
    if opts.on_excluded_edit then
      pcall(opts.on_excluded_edit, suggestion.start, suggestion["end"], suggestion.target, original)
    end
    if opts.on_suggestion then
      pcall(opts.on_suggestion, suggestion, action)
    end
  end

  local function suggestion_menu()
    local candidates = {}
    for position, suggestion in ipairs(suggestions) do
      if not suggestion.applied and not suggestion.stale then
        table.insert(candidates, {
          position = position,
          suggestion = suggestion,
          label = string.format("#%d  %s → %s", position, suggestion.source, suggestion.target),
        })
      end
    end
    if #candidates == 0 then
      notify.info("没有可用建议")
      return
    end
    vim.ui.select(candidates, {
      prompt = "选择建议",
      format_item = function(item)
        return item.label
      end,
    }, function(choice)
      if not choice then
        return
      end
      local suggestion = choice.suggestion
      vim.ui.select({ "总是采纳（写入记忆规则）", "仅本次采纳", "拒绝该建议" }, {
        prompt = string.format("%s → %s", suggestion.source, suggestion.target),
      }, function(action_choice)
        if not action_choice then
          return
        end
        if action_choice:find("总是") then
          apply_suggestion(suggestion, "accept_always")
        elseif action_choice:find("仅本次") then
          apply_suggestion(suggestion, "accept_once")
        else
          suggestion.applied = true
          render_suggestions()
          if opts.on_suggestion then
            pcall(opts.on_suggestion, suggestion, "reject")
          end
        end
      end)
    end)
  end

  local function apply_format()
    if closed or formatting then
      return
    end
    if type(opts.format_fn) ~= "function" then
      notify.info("智能排版不可用")
      return
    end
    formatting = true
    local text = get_buf_text(popup.bufnr)
    opts.format_fn(text, function(ok, err, response)
      formatting = false
      if closed then
        return
      end
      if not ok or type(response) ~= "table" then
        notify.warn("智能排版失败：" .. tostring(err and err.code or "unknown_error"))
        return
      end
      if response.status == "unavailable" or type(response.edits) ~= "table" or #response.edits == 0 then
        notify.info("智能排版无可用修改")
        return
      end
      local current = get_buf_text(popup.bufnr)
      if current ~= text then
        notify.warn("正文已变化，未应用排版")
        return
      end
      local applied = {}
      for i = #response.edits, 1, -1 do
        local edit = response.edits[i]
        local original = current:sub(edit.start + 1, edit["end"])
        current = current:sub(1, edit.start) .. edit.replacement .. current:sub(edit["end"] + 1)
        table.insert(applied, 1, {
          start = edit.start,
          ["end"] = edit["end"],
          replacement = edit.replacement,
          original = original,
        })
        if opts.on_excluded_edit then
          pcall(opts.on_excluded_edit, edit.start, edit["end"], edit.replacement, original)
        end
      end
      set_buf_text(popup.bufnr, current)
      local shift_records = {}
      for _, suggestion in ipairs(suggestions) do
        if not suggestion.applied then
          local delta = 0
          local overlaps = false
          for _, edit in ipairs(response.edits) do
            if edit["end"] <= suggestion.start then
              delta = delta + (#edit.replacement - (edit["end"] - edit.start))
            elseif edit.start < suggestion["end"] then
              overlaps = true
            end
          end
          if overlaps then
            suggestion.stale = true
          elseif delta ~= 0 then
            suggestion.start = suggestion.start + delta
            suggestion["end"] = suggestion["end"] + delta
            table.insert(shift_records, { suggestion = suggestion, delta = delta })
          end
        end
      end
      table.insert(format_stack, { applied = applied, shifts = shift_records })
      render_suggestions()
      notify.info("已应用智能排版（gu 撤销）")
    end)
  end

  local function undo_format()
    if closed then
      return
    end
    local entry = table.remove(format_stack)
    if not entry then
      notify.info("没有可撤销的排版")
      return
    end
    local applied = entry.applied
    local deltas = {}
    local acc = 0
    for i, edit in ipairs(applied) do
      deltas[i] = acc
      acc = acc + (#edit.replacement - (edit["end"] - edit.start))
    end
    local text = get_buf_text(popup.bufnr)
    for i = #applied, 1, -1 do
      local edit = applied[i]
      local pos0 = edit.start + deltas[i]
      text = text:sub(1, pos0) .. edit.original .. text:sub(pos0 + #edit.replacement + 1)
    end
    set_buf_text(popup.bufnr, text)
    for _, record in ipairs(entry.shifts or {}) do
      local suggestion = record.suggestion
      if not suggestion.applied then
        suggestion.start = math.max(0, suggestion.start - record.delta)
        suggestion["end"] = math.max(suggestion.start, suggestion["end"] - record.delta)
        suggestion.stale = false
      end
    end
    render_suggestions()
    notify.info("已撤销智能排版")
  end

  vim.keymap.set("n", "q", cancel, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "<Esc>", cancel, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "<CR>", accept, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set({ "n", "i" }, "<C-s>", accept, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "y", copy, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "p", polish, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "gs", suggestion_menu, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "gf", apply_format, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "gu", undo_format, { buffer = popup.bufnr, nowait = true, silent = true })

  vim.keymap.set("n", "?", function()
    vim.api.nvim_echo({ {
      "Enter/Ctrl-s: paste, y: copy, p: polish, gs: 建议, gf: 智能排版, gu: 撤销排版, q: cancel",
      "Normal",
    } }, false, {})
  end, { buffer = popup.bufnr, nowait = true, silent = true })

  render_suggestions()

  -- Record the tabpage where popup is located, to determine if it's a cross-tab switch
  local popup_tabpage = vim.api.nvim_win_get_tabpage(popup.winid)

  popup:on(event.BufLeave, function()
    -- Delay execution to ensure tabpage switch is complete
    vim.schedule(function()
      -- Check if popup is still valid
      if closed or not popup.winid or not vim.api.nvim_win_is_valid(popup.winid) then
        return
      end
      -- Only close popup when switching buffers within the same tabpage
      -- If cross-tabpage switch, keep popup (user might switch back)
      local current_tabpage = vim.api.nvim_get_current_tabpage()
      if current_tabpage == popup_tabpage then
        close("bufleave")
      end
    end)
  end)

  return {
    close = function()
      close("close")
    end,
    accept = accept,
    cancel = cancel,
    winid = popup.winid,
    bufnr = popup.bufnr,
    get_buf_text = function()
      return get_buf_text(popup.bufnr)
    end,
    is_alive = function()
      return not closed and popup ~= nil and popup.winid ~= nil and vim.api.nvim_win_is_valid(popup.winid)
    end,
  }
end

function M._open_remote(opts, remote)
  local target_mod = (opts.deps and opts.deps.target) or require("s2t.core.target")
  local dispatch_mod = (opts.deps and opts.deps.dispatch) or require("s2t.output.dispatch")
  local cmux_mod = require("s2t.output.cmux")

  local width = math.min(120, math.floor(vim.o.columns * 0.9))
  local height = math.min(30, math.floor(vim.o.lines * 0.8))
  local initial = opts.text or ""
  local tabpage = remote.tabpage or vim.api.nvim_get_current_tabpage()
  local base_version = remote.target and (remote.target.version or remote.target.target_version)
    or 1
  local base_auth_id = remote.target and remote.target.auth_id or nil

  local selected_target = vim.deepcopy(remote.target or {})
  selected_target.version = selected_target.version or base_version
  if selected_target.auth_id == nil then
    selected_target.auth_id = base_auth_id
  end

  local state = "pending"
  local failure_reason = nil
  local border_top = ""
  local border_bottom = ""
  local target_info = nil
  local closed = false
  local bufnr = nil
  local winid = nil
  local preview_seq = 0
  local preview_timer = nil
  local candidates = nil
  local candidates_loading = false
  local pending_tab_presses = 0
  local unknown_text = nil
  local need_ack_unknown = false
  local blocked_previous = false
  local augroup = nil

  local function label_for(target)
    if type(target) ~= "table" then
      return "未绑定目标"
    end
    if type(target.label) == "string" and target.label ~= "" then
      return target.label
    end
    return cmux_mod.format_label(target)
  end

  local function target_summary(target)
    local base = sanitize_text(label_for(target))
    if type(target) ~= "table" then
      return base
    end
    local source = target_source(target)
    local parts = { base }
    if source ~= "cmux" then
      local host = sanitize_text(target.host_label or target.host or "本机")
      if host ~= "" and not base:find(host, 1, true) then
        table.insert(parts, 1, host)
      end
      local loc = type(target.terminal) == "table" and target.terminal or nil
      if loc then
        local location = sanitize_text(string.format("%s:%s.%s",
          tostring(loc.session or target.session_name or "?"),
          tostring(loc.window or target.window_name or "?"),
          tostring(loc.pane or target.pane_id or "?")))
        if location ~= "" and not base:find(location, 1, true) then
          table.insert(parts, location)
        end
      end
    end
    local agent = sanitize_text(target.agent or target.kind)
    if agent ~= "" then
      parts[#parts + 1] = agent
    end
    local sid = short_session(target.session_id)
    if sid ~= "" then
      parts[#parts + 1] = sid
    end
    return table.concat(parts, " · ")
  end

  local function actions_bottom_hint(target)
    local actions, why = target_action_info(target)
    local submit_hint = actions.submit and "Enter 提交" or "Enter 提交不可用"
    local fill_hint = actions.fill and "C-s 填入" or "C-s 填入不可用"
    if not actions.submit and not actions.fill then
      local reason = tostring(why or "no_verified_action")
      if #reason > 24 then
        reason = reason:sub(1, 24) .. "…"
      end
      return " 仅诊断（动作已禁用：" .. reason .. "） | Tab 切换目标 | f 重闪 | y 复制 | p 润色 | q 取消 "
    end
    local parts = { submit_hint, fill_hint, "Tab 切换目标", "f 重闪", "y 复制", "p 润色", "q 取消" }
    if (not actions.submit or not actions.fill) and why then
      local reason = tostring(why)
      if #reason > 24 then
        reason = reason:sub(1, 24) .. "…"
      end
      submit_hint = actions.submit and "Enter 提交" or ("Enter 提交不可用(" .. reason .. ")")
      fill_hint = actions.fill and "C-s 填入" or ("C-s 填入不可用(" .. reason .. ")")
      parts[1], parts[2] = submit_hint, fill_hint
    end
    return " " .. table.concat(parts, " | ") .. " "
  end

  local function marker_for(info)
    if not info then
      return ""
    end
    if info.status == "hidden" then
      return " [隐藏：" .. cmux_mod.hidden_reason_text(info.reason) .. "]"
    elseif info.status == "missing" or info.status == "identity_changed" then
      return " [" .. cmux_mod.hidden_reason_text(info.reason or info.status) .. "]"
    elseif info.status == "error" then
      return " [预览失败：" .. tostring(info.reason or info.error or "error") .. "]"
    elseif info.flash_failed then
      return " [闪烁失败：" .. tostring(info.flash_error or info.reason or "flash_failed") .. "]"
    elseif info.visible then
      return " [可见]"
    elseif info.background or info.reason then
      local label = {
        detached = "已分离",
        window_background = "后台窗口",
        pane_background = "后台窗格",
      }
      local reason = tostring(info.reason or "background")
      return " [后台：" .. (label[reason] or cmux_mod.hidden_reason_text(reason)) .. "]"
    end
    return ""
  end

  local popup

  local function is_alive()
    return not closed and popup ~= nil and popup.winid ~= nil
      and vim.api.nvim_win_is_valid(popup.winid)
  end

  local function update_border()
    if not popup then
      return
    end
    local state_label = STATE_LABELS[state] or state
    border_top = string.format(" %s | %s%s ", state_label, target_summary(selected_target),
      marker_for(target_info))
    if state == "pending" then
      border_bottom = actions_bottom_hint(selected_target)
    elseif state == "sending" then
      border_bottom = " 正在发送，等待接收端回执；请勿重复确认或改投目标 "
    elseif state == "accepted" then
      if blocked_previous then
        border_bottom = " 上次请求待核对，本次未发送：请先核对接收端，禁止自动重发；编辑正文后可重新确认 "
      else
        border_bottom = " 已受理待核对：请先核对接收端，禁止自动重发；编辑正文后可重新确认 "
      end
    elseif state == "unknown" then
      if blocked_previous then
        border_bottom = " 上次请求待核对，本次未发送：请先核对接收端，禁止自动重试；编辑正文后可重新确认 "
      else
        border_bottom = " 结果未知：请先核对接收端，禁止自动重试；编辑正文后可重新确认 "
      end
    elseif state == "failed" then
      local reason = tostring(failure_reason or "失败")
      if #reason > 60 then
        reason = reason:sub(1, 60) .. "…"
      end
      border_bottom = " 失败：" .. reason .. " | 保留正文与目标，可复制、重选或修正后重试 "
    elseif state == "filled" then
      border_bottom = " 已填入目标（仅填入，未提交） "
    elseif state == "submitted" then
      border_bottom = " 已提交到目标（不代表 Agent 已回复） "
    end
    if is_alive() and popup.border then
      pcall(popup.border.set_text, popup.border, "top", border_top, "center")
      pcall(popup.border.set_text, popup.border, "bottom", border_bottom, "center")
    end
  end

  local function on_close_cleanup()
    stop_timer(preview_timer)
    preview_timer = nil
    if augroup then
      pcall(vim.api.nvim_del_augroup_by_id, augroup)
      augroup = nil
    end
  end

  local function close_ui(reason)
    if closed then
      return
    end
    local alive = popup ~= nil and popup.winid ~= nil and vim.api.nvim_win_is_valid(popup.winid)
    closed = true
    on_close_cleanup()
    if alive then
      pcall(popup.unmount, popup)
    end
    if remote.on_close then
      pcall(remote.on_close, reason or "close")
    end
  end

  local function set_modifiable(value)
    if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
      pcall(vim.api.nvim_set_option_value, "modifiable", value and true or false, { buf = bufnr })
    end
  end

  local function read_text()
    if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
      return get_buf_text(0)
    end
    return get_buf_text(bufnr)
  end

  local function notify_preview_failure(res)
    if res.background and res.status == "ok" then
      if res.reason and res.reason ~= "" then
        local reason = tostring(res.reason)
        local reason_label = ({
          detached = "已分离",
          window_background = "后台窗口",
          pane_background = "后台窗格",
        })[reason] or cmux_mod.hidden_reason_text(reason)
        notify.info(string.format("目标在后台（%s）：%s", reason_label, sanitize_text(label_for(selected_target))))
      end
      return
    end
    if res.status == "hidden" then
      notify.warn(string.format("目标不可见：%s（%s）", label_for(selected_target),
        cmux_mod.hidden_reason_text(res.reason)))
    elseif res.flash_failed then
      notify.warn(string.format("目标闪烁失败：%s（%s）", label_for(selected_target),
        tostring(res.flash_error or res.reason or "flash_failed")))
    elseif res.status == "missing" or res.status == "identity_changed" then
      notify.warn(string.format("目标失效：%s", cmux_mod.hidden_reason_text(res.reason or res.status)))
    elseif res.status == "error" then
      notify.warn(string.format("读取目标拓扑失败：%s", tostring(res.reason or res.error or "error")))
    end
  end

  local function invalidate_preview()
    preview_seq = preview_seq + 1
    stop_timer(preview_timer)
    preview_timer = nil
  end

  local function run_preview(seq, target_snapshot)
    if not is_alive() or seq ~= preview_seq then
      return
    end
    target_mod.preview(target_snapshot, { flash = true }, function(res)
      if not is_alive() or seq ~= preview_seq then
        return
      end
      if state == "sending" or state == "filled" or state == "submitted" then
        return
      end
      target_info = res
      notify_preview_failure(res)
      update_border()
    end)
  end

  local function schedule_preview(delay_ms)
    if not is_alive() then
      return
    end
    preview_seq = preview_seq + 1
    local seq = preview_seq
    stop_timer(preview_timer)
    local target_snapshot = vim.deepcopy(selected_target)
    local timer = uv.new_timer()
    preview_timer = timer
    local delay = delay_ms or 0
    timer:start(delay, 0, function()
      vim.schedule(function()
        stop_timer(timer)
        if preview_timer == timer then
          preview_timer = nil
        end
        if seq == preview_seq then
          run_preview(seq, target_snapshot)
        end
      end)
    end)
  end

  local cycle_selected

  local function load_candidates(auto_cycle_presses)
    if candidates or candidates_loading then
      return
    end
    candidates_loading = true
    target_mod.list_candidates({ tabpage = tabpage }, function(res)
      candidates_loading = false
      if not is_alive() then
        return
      end
      if not res or not res.ok or type(res.candidates) ~= "table" or #res.candidates == 0 then
        pending_tab_presses = 0
        local hidden = tonumber(type(res) == "table" and res.scope_hidden_count or nil) or 0
        local msg = "没有可切换的 Claude Code / Pi / OMP 目标"
        if hidden > 0 then
          msg = msg .. string.format("（当前工作区/目录外已隐藏 %d 个；output.target_scope = \"all\" 显示全部）", hidden)
        end
        notify.warn(msg)
        return
      end
      candidates = res.candidates
      local presses = pending_tab_presses
      pending_tab_presses = 0
      if auto_cycle_presses ~= false and presses <= 0 then
        presses = 1
      end
      if presses > 0 then
        for _ = 1, presses do
          cycle_selected()
        end
      end
    end)
  end

  local function apply_selected(target, info_override)
    if not target then
      return
    end
    selected_target = vim.deepcopy(target)
    selected_target.version = selected_target.version or base_version
    if selected_target.auth_id == nil then
      selected_target.auth_id = base_auth_id
    end
    if info_override then
      target_info = info_override
    end
    state = "pending"
    failure_reason = nil
    unknown_text = nil
    need_ack_unknown = false
    blocked_previous = false
    update_border()
  end

  cycle_selected = function()
    if not is_alive() then
      return
    end
    if state == "sending" or state == "unknown" or state == "accepted" then
      if state == "sending" then
        notify.warn("发送进行中，禁止切换目标")
      elseif state == "accepted" then
        notify.warn("已受理待核对，请先核对接收端或编辑正文后再操作")
      else
        notify.warn("结果未知，请先核对接收端或编辑正文后再操作")
      end
      return
    end
    if not candidates then
      pending_tab_presses = pending_tab_presses + 1
      if candidates_loading then
        return
      end
      load_candidates(true)
      return
    end
    if #candidates == 0 then
      notify.warn("没有可切换的 Claude Code / Pi / OMP / Codex 目标")
      return
    end
    local idx = 0
    local selected_key = target_identity_key(selected_target)
    for i, c in ipairs(candidates) do
      if target_identity_key(c) == selected_key then
        idx = i
        break
      end
    end
    local next_idx = idx == 0 and 1 or (idx % #candidates) + 1
    local candidate = vim.deepcopy(candidates[next_idx])
    local info = {
      status = candidate.visible and "ok" or "hidden",
      visible = candidate.visible == true,
      reason = candidate.reason,
      label = candidate.label,
      flashed = false,
    }
    apply_selected(candidate, info)
    invalidate_preview()
    schedule_preview(15)
  end

  local function on_buf_changed()
    vim.schedule(function()
      if not is_alive() or (state ~= "unknown" and state ~= "accepted") then
        return
      end
      local current = read_text()
      if current ~= unknown_text then
        state = "pending"
        unknown_text = nil
        need_ack_unknown = true
        blocked_previous = false
        failure_reason = nil
        update_border()
        notify.info("正文已修改，可重新确认；请确认已核对接收端")
      end
    end)
  end

  local function finish_failure(message)
    state = "failed"
    failure_reason = message
    blocked_previous = false
    set_modifiable(true)
    update_border()
  end

  local function confirm_action(action)
    if not is_alive() then
      return
    end
    if state == "sending" then
      notify.warn("提交进行中，已屏蔽重复确认")
      return
    end
    if state == "accepted" then
      notify.warn("目标已受理待核对，请先核对接收端；禁止自动重发")
      return
    end
    if state == "unknown" then
      notify.warn("结果未知，请先核对接收端；禁止自动重试")
      return
    end
    if state == "filled" or state == "submitted" then
      return
    end
    if target_info and (target_info.status == "missing" or target_info.status == "identity_changed") then
      finish_failure("目标失效：" .. cmux_mod.hidden_reason_text(
        target_info.reason or target_info.status))
      notify.error("S2T 目标失效，未写入：" .. cmux_mod.hidden_reason_text(
        target_info.reason or target_info.status) .. "；请复制或重选目标")
      return
    end
    local action_source = target_source(selected_target)
    if action_source == "cmux" and target_info
      and (target_info.status == "hidden" or target_info.visible == false) then
      local reason_text = cmux_mod.hidden_reason_text(target_info.reason or "hidden")
      finish_failure("目标不可见：" .. reason_text)
      notify.error("S2T 目标不可见，未写入：" .. reason_text .. "；正文已保留，请切换工作区、按 f 重试预览或重选目标")
      return
    end
    if target_info and target_info.status == "error" then
      finish_failure("目标状态未知：" .. tostring(target_info.reason or target_info.error or "error"))
      notify.error("S2T 目标状态未知，已停止写入；请按 f 重试预览或重选目标")
      return
    end

    local final_text = read_text()
    local valid, code, message = dispatch_mod.validate_text(final_text)
    if not valid then
      finish_failure(message or code or "文本无效")
      notify.error("S2T 发送失败：" .. tostring(message or code or "文本无效"))
      return
    end
    local cached_allowed, cached_reason = target_action_allowed(selected_target, action)
    if not cached_allowed then
      local why = cached_reason == "no_verified_action"
        and "版本或能力未验证，动作已禁用"
        or tostring(cached_reason or "目标不支持该动作")
      finish_failure("动作不可用：" .. why)
      notify.error("S2T 当前目标不支持该动作，已停止发送：" .. why
        .. "；正文与目标已保留，可复制或重选目标")
      return
    end

    local snapshot_text = final_text
    local snapshot_target = vim.deepcopy(selected_target)
    state = "sending"
    failure_reason = nil
    blocked_previous = false
    set_modifiable(false)
    update_border()

    local function dispatch_request()
      local ack = need_ack_unknown
      local handle = dispatch_mod.request({
        target = snapshot_target,
        action = action,
        text = snapshot_text,
        tabpage = tabpage,
        timeout_ms = remote.timeout_ms,
        transport = remote.transport,
        adapter = remote.adapter,
        acknowledge_unknown = ack,
      }, function(result)
        if result and (result.status == "filled" or result.status == "submitted"
          or (result.ok == true and result.status ~= "accepted" and result.status ~= "unknown")) then
          if ack then
            need_ack_unknown = false
          end
          state = result.status == "submitted" and "submitted" or "filled"
          failure_reason = nil
          update_border()
          if remote.on_result then
            pcall(remote.on_result, result, action, snapshot_text)
          end
          notify.info(state == "filled" and "S2T 已填入目标" or "S2T 已提交到目标")
          close_ui("success")
          if not (target_info and (target_info.status == "hidden" or target_info.visible == false)) then
            pcall(target_mod.preview, snapshot_target, { flash = true }, function() end)
          end
        elseif result and result.status == "accepted" then
          local prior_blocked = result.code == "accepted_requires_review"
          state = "accepted"
          blocked_previous = prior_blocked
          failure_reason = prior_blocked
            and "该目标有上一次待核对的请求，本次未发送；请先核对接收端，编辑正文后可重新确认"
            or (result.message or "目标已受理但未确认完成，请先核对接收端；禁止自动重发")
          unknown_text = snapshot_text
          need_ack_unknown = false
          set_modifiable(true)
          update_border()
          if prior_blocked then
            notify.warn(string.format("S2T 本次未发送：%s", tostring(failure_reason)))
          else
            notify.warn(string.format("S2T 已受理待核对：%s", tostring(failure_reason)))
          end
          if remote.on_result then
            pcall(remote.on_result, result, action, snapshot_text)
          end
        elseif result and result.status == "unknown" then
          local prior_blocked = result.code == "unknown_requires_review"
          state = "unknown"
          blocked_previous = prior_blocked
          failure_reason = prior_blocked
            and "该目标有上一次未核对的请求，本次未发送；请先核对接收端，编辑正文后可重新确认"
            or (result.message or "写入结果未知，请先核对接收端；禁止自动重试")
          unknown_text = snapshot_text
          need_ack_unknown = false
          set_modifiable(true)
          update_border()
          if prior_blocked then
            notify.warn(string.format("S2T 本次未发送：%s", tostring(failure_reason)))
          else
            notify.warn(string.format("S2T 结果未知：%s", tostring(failure_reason)))
          end
          if remote.on_result then
            pcall(remote.on_result, result, action, snapshot_text)
          end
        else
          local msg = result and (result.message or result.code) or "发送失败"
          finish_failure(msg)
          notify.error(string.format("S2T 发送失败（%s）：%s", tostring(action), tostring(msg)))
          if remote.on_result then
            pcall(remote.on_result, result or { status = "failed", code = "unknown_error" },
              action, snapshot_text)
          end
        end
      end)
      if handle and handle.state == "sending" and ack then
        need_ack_unknown = false
      end
    end

    if type(target_mod.revalidate) == "function" then
      target_mod.revalidate(snapshot_target, {
        preview_opts = remote.preview_opts,
        receiver_inspect = remote.receiver_inspect,
      }, function(rv)
        if not is_alive() or state ~= "sending" then
          return
        end
        if not rv or not rv.ok then
          local reason_key = rv and (rv.reason or rv.status) or "revalidate_failed"
          local reason_text = cmux_mod.hidden_reason_text
            and cmux_mod.hidden_reason_text(reason_key) or tostring(reason_key)
          if reason_text == reason_key then
            reason_text = tostring(reason_key)
          else
            reason_text = reason_text .. " (" .. tostring(reason_key) .. ")"
          end
          finish_failure("目标已变化或不可用：" .. reason_text)
          notify.error("S2T 目标已变化或不可用，已停止发送：" .. reason_text
            .. "；正文已保留，请重新预览或重选目标")
          return
        end
        local fresh_actions = rv.actions or selected_target.actions
        local probe = vim.tbl_extend("force", {}, selected_target, {
          actions = fresh_actions,
          capability_reason = rv.capability_reason or selected_target.capability_reason,
        })
        local fresh_allowed, fresh_reason = target_action_allowed(probe, action)
        if not fresh_allowed then
          local why = fresh_reason == "no_verified_action"
            and "版本或能力未验证，动作已禁用"
            or tostring(fresh_reason or "目标不支持该动作")
          finish_failure("动作不可用：" .. why)
          notify.error("S2T 目标当前不支持该动作，已停止发送：" .. why .. "；正文已保留")
          return
        end
        if rv.target then
          for _, field in ipairs({ "label", "host", "host_label", "location", "terminal",
            "session_name", "session_title", "window_name", "window_title",
            "pane_id", "pane_tty", "attached", "visible", "hidden_reason", "window_index", "pane_index" }) do
            if rv.target[field] ~= nil then
              selected_target[field] = vim.deepcopy(rv.target[field])
              snapshot_target[field] = vim.deepcopy(rv.target[field])
            end
          end
        end
        if type(fresh_actions) == "table" then
          selected_target.actions = vim.deepcopy(fresh_actions)
          snapshot_target.actions = vim.deepcopy(fresh_actions)
        end
        if rv.generation ~= nil then
          selected_target.generation = rv.generation
          snapshot_target.generation = rv.generation
        end
        if rv.capability_reason ~= nil then
          selected_target.capability_reason = rv.capability_reason
          snapshot_target.capability_reason = rv.capability_reason
        end
        dispatch_request()
      end)
    else
      dispatch_request()
    end
  end

  local function cancel()
    if not is_alive() then
      return
    end
    if state == "sending" then
      notify.warn("发送进行中，请等待回执")
      return
    end
    close_ui("cancel")
    vim.schedule(function()
      if remote.on_cancel then
        remote.on_cancel()
      end
    end)
  end

  local function copy()
    vim.fn.setreg("+", read_text())
    notify.info("Copied to clipboard")
  end

  local function polish()
    if not is_alive() then
      return
    end
    if state == "sending" then
      notify.warn("发送进行中，请等待回执")
      return
    end
    if state == "accepted" then
      notify.warn("已受理待核对，请先核对接收端或编辑正文后再润色")
      return
    end
    if state == "unknown" then
      notify.warn("结果未知，请先核对接收端或编辑正文后再润色")
      return
    end
    local text = read_text()
    local target_snapshot = vim.deepcopy(selected_target)
    close_ui("polish")
    vim.schedule(function()
      if remote.on_polish then
        remote.on_polish(text, target_snapshot)
      end
    end)
  end

  local function reflash()
    if not is_alive() then
      return
    end
    if state == "sending" then
      return
    end
    schedule_preview(0)
  end

  -- Remote mode border shows target and state outside the text body.
  border_top = string.format(" %s | %s ", STATE_LABELS.pending, target_summary(selected_target))
  border_bottom = actions_bottom_hint(selected_target)

  popup = Popup({
    relative = "editor",
    position = "50%",
    size = { width = width, height = height },
    border = {
      style = "rounded",
      text = {
        top = border_top,
        top_align = "center",
        bottom = border_bottom,
        bottom_align = "center",
      },
    },
    enter = opts.enter == true,
    focusable = true,
    win_options = { winblend = 5, wrap = true, linebreak = true, breakindent = true },
  })

  popup:mount()
  bufnr = popup.bufnr
  winid = popup.winid

  vim.api.nvim_set_option_value("buftype", "nofile", { buf = popup.bufnr })
  vim.api.nvim_set_option_value("swapfile", false, { buf = popup.bufnr })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = popup.bufnr })
  vim.api.nvim_set_option_value("modifiable", true, { buf = popup.bufnr })

  set_buf_text(popup.bufnr, initial)

  augroup = vim.api.nvim_create_augroup("S2TConfirmRemote_" .. tostring(bufnr), { clear = true })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = augroup,
    buffer = popup.bufnr,
    callback = on_buf_changed,
  })

  vim.keymap.set("n", "q", cancel, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "<Esc>", cancel, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "<CR>", function()
    confirm_action("submit")
  end, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set({ "n", "i" }, "<C-s>", function()
    confirm_action("fill")
  end, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "<Tab>", function()
    cycle_selected()
  end, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "f", reflash, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "y", copy, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "p", polish, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "?", function()
    vim.api.nvim_echo({ {
      "Enter: submit, Ctrl-s: fill, Tab: cycle target, f: flash, y: copy, p: polish, q: cancel",
      "Normal",
    } }, false, {})
  end, { buffer = popup.bufnr, nowait = true, silent = true })

  local popup_tabpage = vim.api.nvim_win_get_tabpage(popup.winid)
  popup:on(event.BufLeave, function()
    vim.schedule(function()
      if not is_alive() then
        return
      end
      local current_tabpage = vim.api.nvim_get_current_tabpage()
      if current_tabpage == popup_tabpage then
        if state == "sending" then
          return
        end
        if state == "pending" or state == "failed" or state == "unknown" then
          cancel()
        else
          close_ui("bufleave")
        end
      end
    end)
  end)

  update_border()
  schedule_preview(0)
  load_candidates(false)

  return {
    close = function()
      close_ui("close")
    end,
    accept = function()
      confirm_action("submit")
    end,
    cancel = cancel,
    submit = function()
      confirm_action("submit")
    end,
    fill = function()
      confirm_action("fill")
    end,
    cycle_target = function()
      cycle_selected()
    end,
    winid = popup.winid,
    bufnr = popup.bufnr,
    is_alive = is_alive,
    get_state = function()
      return state
    end,
    get_target = function()
      return vim.deepcopy(selected_target)
    end,
    get_target_info = function()
      return vim.deepcopy(target_info)
    end,
    get_border_text = function()
      return { top = border_top, bottom = border_bottom }
    end,
    get_failure_reason = function()
      return failure_reason
    end,
    get_buf_text = read_text,
  }
end

return M
