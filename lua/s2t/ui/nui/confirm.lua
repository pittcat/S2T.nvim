local Popup = require("nui.popup")
local event = require("nui.utils.autocmd").event

local notify = require("s2t.ui.notify")
local memory_hits = require("s2t.ui.nui.memory_hits")
local memory_details = require("s2t.ui.nui.memory_details")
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
  if type(target.location) == "table" and target.location.type == "ssh_tty" then
    return "ssh"
  end
  if type(target.location) == "table" and target.location.type == "tmux" then
    return target.host and "ssh" or "tmux"
  end
  return "cmux"
end

local function is_ssh_tty_target(target)
  return type(target) == "table" and type(target.location) == "table"
    and target.location.type == "ssh_tty"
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
  if loc.type == "ssh_tty" then
    return table.concat({
      "ssh_tty", tostring(target.host or ""), tostring(loc.location_id or ""),
      tostring(target.session_id or ""), tostring(target.agent or target.kind or ""),
      tostring(target.generation or ""),
    }, "|")
  end
  return table.concat({
    source, tostring(target.host or "local"), tostring(loc.socket or ""),
    tostring(loc.server_pid or ""), tostring(loc.server_start or ""),
    tostring(loc.pane_id or target.pane_id or ""), tostring(target.session_id or ""),
    tostring(target.agent or target.kind or ""), tostring(target.generation or ""),
  }, "|")
end

local function active_memory_config()
  local ok, config = pcall(require, "s2t.config")
  if not ok or type(config) ~= "table" or type(config.get) ~= "function" then
    return {}
  end
  local cfg = config.get()
  return type(cfg) == "table" and type(cfg.memory) == "table" and cfg.memory or {}
end

---Attach shared replacement/list/review features to a mounted confirm buffer.
---Returns { controller, details, cleanup } so both local and remote confirms
---bind the exact same behavior and teardown.
local function attach_memory_features(params)
  local opts = params.opts or {}
  local bufnr = params.bufnr
  local winid = params.winid
  local memory_cfg = params.memory_cfg or active_memory_config()
  local controller = memory_hits.new({
    bufnr = bufnr,
    winid = winid,
    opts = {
      replacements = opts.replacements,
      suggestions = opts.suggestions,
      suggestions_enabled = opts.suggestions_enabled ~= false
        and memory_cfg.suggestions ~= false,
      on_preview_request = opts.on_preview_request,
    },
    get_text = function()
      if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
        return get_buf_text(bufnr)
      end
      return ""
    end,
    memory_cfg = memory_cfg,
    show_highlight = (opts.show_highlight ~= false) and memory_cfg.highlight ~= false,
    edit_debounce_ms = opts.edit_debounce_ms,
    can_edit = function()
      if type(params.can_edit) == "function" then
        return params.can_edit() == true
      end
      return true
    end,
    on_excluded_edits = function(list, invalid)
      if type(opts.on_excluded_edits) == "function" then
        pcall(opts.on_excluded_edits, list, invalid)
      end
    end,
    on_restore_once = function(hit, restore, invalid)
      if type(opts.on_restore_once) == "function" then
        local ok, ret = pcall(opts.on_restore_once, hit, restore, invalid)
        if ok then
          return ret
        end
      end
      return true
    end,
    on_edit_settled = function(text, version)
      if type(opts.on_edit_settled) == "function" then
        pcall(opts.on_edit_settled, text, version)
      end
    end,
  })

  local parent_popup = params.parent_popup
  local function default_parent_size()
    return math.min(120, math.floor(vim.o.columns * 0.9)),
      math.min(30, math.floor(vim.o.lines * 0.8))
  end
  local details = memory_details.new({
    parent_win = winid,
    resize_parent = function(width, height)
      if parent_popup and type(parent_popup.update_layout) == "function" then
        pcall(parent_popup.update_layout, parent_popup, {
          size = { width = width, height = height },
        })
      elseif winid and vim.api.nvim_win_is_valid(winid) then
        pcall(vim.api.nvim_win_set_config, winid, { width = width, height = height })
      end
    end,
    restore_parent_size = function()
      local width, height = default_parent_size()
      if parent_popup and type(parent_popup.update_layout) == "function" then
        pcall(parent_popup.update_layout, parent_popup, {
          size = { width = width, height = height },
        })
      elseif winid and vim.api.nvim_win_is_valid(winid) then
        pcall(vim.api.nvim_win_set_config, winid, { width = width, height = height })
      end
    end,
    get_hits = function() return controller:get_hits() end,
    get_candidates = function() return controller:get_candidates() end,
    get_analysis_reason = function() return controller:get_analysis_reason() end,
    on_select = function(hit)
      controller:set_selected_hit(hit)
      controller:update_selected_cursor(hit)
      if type(params.on_selection_changed) == "function" then
        pcall(params.on_selection_changed, hit)
      end
    end,
    on_enter_review = function(hit)
      controller:set_selected_hit(hit)
      if type(params.on_review_changed) == "function" then
        pcall(params.on_review_changed, true)
      end
    end,
    on_leave_review = function(mode, selected, pre_cursor)
      controller:set_selected_hit(selected)
      if type(params.on_review_changed) == "function" then
        pcall(params.on_review_changed, false)
      end
      if winid and vim.api.nvim_win_is_valid(winid) then
        if mode == "restore" and pre_cursor then
          pcall(vim.api.nvim_win_set_cursor, winid, pre_cursor)
        elseif selected then
          controller:update_selected_cursor(selected)
        end
      end
      if type(params.on_selection_changed) == "function" then
        pcall(params.on_selection_changed, selected)
      end
    end,
    on_restore = function(hit)
      controller:_restore_hit(hit)
    end,
    on_edit = function(hit)
      controller:edit_selected()
    end,
    on_disable = function(hit)
      controller:offer_disable(hit)
    end,
    on_toggle = function()
      details:toggle()
    end,
    on_help = function()
      controller:_help_echo()
    end,
    on_blocked_action = function()
      notify.info("核对列表中不能填入；请按 Enter/Esc 回正文")
    end,
  })
  controller:attach_details(details)

  local augroup = vim.api.nvim_create_augroup("S2TConfirmMemory_" .. tostring(bufnr), { clear = true })
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = augroup,
    buffer = bufnr,
    callback = function()
      vim.schedule(function()
        if controller.closed then
          return
        end
        local cur = vim.api.nvim_get_current_win()
        if cur ~= winid then
          return
        end
        local hit = controller:hit_at_cursor()
        if hit and controller.selected_hit_id ~= hit.id then
          controller:set_selected_hit(hit)
          if details.selected_id ~= hit.id then
            details.selected_id = hit.id
            details:refresh()
          end
        end
      end)
    end,
  })
  vim.api.nvim_create_autocmd("VimResized", {
    group = augroup,
    callback = function()
      vim.schedule(function()
        if not controller.closed then
          controller:refresh()
          details:update_layout()
        end
      end)
    end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = augroup,
    pattern = tostring(winid),
    callback = function()
      vim.schedule(function()
        if not controller.closed then
          controller:close()
        end
        if not details.closed then
          details:close()
        end
      end)
    end,
  })
  if type(params.on_external_leave) == "function" then
    vim.api.nvim_create_autocmd("WinLeave", {
      group = augroup,
      callback = function()
        local leaving = vim.api.nvim_get_current_win()
        local left_owned = leaving == winid
          or (details.winid and leaving == details.winid)
        if left_owned then
          params.on_external_leave()
        end
      end,
    })
  end
  controller:reanchor()
  controller:refresh()
  details:show()

  local function cleanup()
    controller:close()
    details:close()
    pcall(vim.api.nvim_del_augroup_by_id, augroup)
  end

  -- Syncing adapter-excluded positions before the window closes guarantees
  -- the session sees the final offsets, including after native undo/redo.
  local function sync_before_exit()
    controller:_resolve_marks()
    controller:sync_excluded()
  end

  if params.arbitrary_owned then
    params.arbitrary_owned(controller, details, cleanup, sync_before_exit)
  end
  return {
    controller = controller,
    details = details,
    cleanup = cleanup,
    sync_before_exit = sync_before_exit,
  }
end

---@param opts table
function M.open(opts)
  opts = opts or {}

  local remote = opts.remote
  if remote then
    return M._open_remote(opts, remote)
  end

  -- Local mode.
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
      text = {
        top = " " .. title .. " ",
        top_align = "center",
        bottom = " Enter 确认 | C-s 填入 | gm 核对 | gz 列表 | gr 手改 | ? 帮助 ",
        bottom_align = "center",
      },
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
  local mem_features = nil
  local format_stack = {}
  local format_seq = 0
  local formatting = false

  local function close(reason)
    if closed then
      return
    end
    closed = true
    if mem_features and mem_features.cleanup then
      mem_features.cleanup()
    end
    mem_features = nil
    if popup and popup.winid and vim.api.nvim_win_is_valid(popup.winid) then
      popup:unmount()
    end
    if opts.on_close then
      pcall(opts.on_close, reason or "close")
    end
  end

  local function controller()
    return mem_features and mem_features.controller or nil
  end

  local function accept()
    if closed then
      return
    end
    local text = get_buf_text(popup.bufnr)
    if mem_features and mem_features.sync_before_exit then
      mem_features.sync_before_exit()
    end
    if type(opts.on_before_accept) == "function" then
      pcall(opts.on_before_accept, text)
    end
    close("accept")
    vim.schedule(function()
      if opts.on_accept then
        opts.on_accept(text)
      end
    end)
  end

  local function cancel()
    if closed then
      return
    end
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
    if closed then
      return
    end
    local text = get_buf_text(popup.bufnr)
    if mem_features and mem_features.sync_before_exit then
      mem_features.sync_before_exit()
    end
    close("polish")
    vim.schedule(function()
      if opts.on_polish then
        opts.on_polish(text)
      end
    end)
  end

  local function suggestion_menu()
    local ctrl = controller()
    if not ctrl then
      notify.info("没有可用建议")
      return
    end
    local candidates = {}
    for _, hit in ipairs(ctrl:active_suggestions()) do
      candidates[#candidates + 1] = hit
    end
    if #candidates == 0 then
      notify.info("没有可用建议")
      return
    end
    vim.ui.select(candidates, {
      prompt = "选择建议",
      format_item = function(hit)
        return string.format("#%d  %s → %s", hit.ordinal, hit.source, hit.target)
      end,
    }, function(hit)
      if not hit or closed then
        return
      end
      vim.ui.select({ "总是采纳（写入记忆规则）", "仅本次采纳", "拒绝该建议" }, {
        prompt = string.format("%s → %s", hit.source, hit.target),
      }, function(action_choice)
        if not action_choice or closed then
          return
        end
        if action_choice:find("总是") then
          local ok, original, orig_start, orig_end = ctrl:apply_suggestion(hit, hit.target)
          if not ok then
            return
          end
          if opts.on_excluded_edit then
            pcall(opts.on_excluded_edit, orig_start, orig_end, hit.target, original)
          end
          if opts.on_suggestion then
            pcall(opts.on_suggestion, hit.suggestion or hit, "accept_always")
          end
        elseif action_choice:find("仅本次") then
          local ok, original, orig_start, orig_end = ctrl:apply_suggestion(hit, hit.target)
          if not ok then
            return
          end
          if opts.on_excluded_edit then
            pcall(opts.on_excluded_edit, orig_start, orig_end, hit.target, original)
          end
          if opts.on_suggestion then
            pcall(opts.on_suggestion, hit.suggestion or hit, "accept_once")
          end
        else
          ctrl:reject_suggestion(hit)
          if opts.on_suggestion then
            pcall(opts.on_suggestion, hit.suggestion or hit, "reject")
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
    local ctrl = controller()
    if not ctrl then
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
      local sorted = {}
      for _, edit in ipairs(response.edits) do
        if type(edit) == "table" and type(edit.start) == "number"
          and type(edit["end"]) == "number" and type(edit.replacement) == "string"
          and edit.start >= 0 and edit["end"] >= edit.start and edit["end"] <= #current then
          sorted[#sorted + 1] = edit
        end
      end
      table.sort(sorted, function(a, b)
        if a.start ~= b.start then
          return a.start < b.start
        end
        return a["end"] < b["end"]
      end)
      local saved = {}
      local delta = 0
      for _, edit in ipairs(sorted) do
        local ns = edit.start + delta
        local ne = ns + #edit.replacement
        saved[#saved + 1] = {
          start = edit.start,
          ["end"] = edit["end"],
          replacement = edit.replacement,
          original = current:sub(edit.start + 1, edit["end"]),
          new_start = ns,
          new_end = ne,
        }
        delta = delta + (#edit.replacement - (edit["end"] - edit.start))
      end
      -- Apply descending so earlier offsets stay valid.
      for i = #sorted, 1, -1 do
        local edit = sorted[i]
        local ok_apply = ctrl:replace_range(edit.start, edit["end"], edit.replacement)
        if not ok_apply then
          notify.warn("智能排版应用失败")
          return
        end
      end
      ctrl:reanchor()
      format_seq = format_seq + 1
      local format_id = format_seq
      for _, item in ipairs(saved) do
        ctrl:add_excluded_edit(item.new_start, item.new_end, item.replacement, item.original, {
          format_id = format_id,
        })
        if opts.on_excluded_edit then
          pcall(opts.on_excluded_edit, item.start, item["end"], item.replacement, item.original)
        end
      end
      table.insert(format_stack, {
        id = format_id,
        edits = saved,
      })
      ctrl:refresh()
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
    local ctrl = controller()
    if not ctrl then
      return
    end
    if entry.id then
      ctrl:remove_format_exclusions(entry.id)
    end
    -- Compute final positions for each forward edit, then revert descending.
    local delta = 0
    local positions = {}
    for _, edit in ipairs(entry.edits) do
      local final_start = edit.start + delta
      positions[#positions + 1] = {
        final_start = final_start,
        final_end = final_start + #edit.replacement,
        edit = edit,
      }
      delta = delta + (#edit.replacement - (edit["end"] - edit.start))
    end
    for i = #positions, 1, -1 do
      local item = positions[i]
      local ok_apply = ctrl:replace_range(item.final_start, item.final_end, item.edit.original)
      if not ok_apply then
        notify.warn("撤销排版失败")
        return
      end
    end
    ctrl:reanchor()
    ctrl:refresh()
    notify.info("已撤销智能排版")
  end

  local function toggle_details()
    if not mem_features then
      return
    end
    mem_features.details:toggle()
  end

  local function enter_review()
    local ctrl = controller()
    if ctrl then
      ctrl:enter_review()
    end
  end

  local function restore_at_cursor()
    local ctrl = controller()
    if ctrl then
      ctrl:restore_at_cursor()
    end
  end

  local function request_preview()
    local ctrl = controller()
    if ctrl then
      ctrl:request_preview()
    end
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
  vim.keymap.set("n", "gr", request_preview, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "?", function()
    local ctrl = controller()
    if ctrl then
      ctrl:_help_echo()
    else
      vim.api.nvim_echo({ {
        "Enter/Ctrl-s: paste, y: copy, p: polish, gs: 建议, gf: 智能排版, gu: 撤销排版, q: cancel",
        "Normal",
      } }, false, {})
    end
  end, { buffer = popup.bufnr, nowait = true, silent = true })

  local function is_internal_window(win)
    if not win or not vim.api.nvim_win_is_valid(win) then
      return false
    end
    if mem_features and mem_features.details:is_own_window(win) then
      return true
    end
    local ok, owned = pcall(function()
      return vim.w[win].s2t_owned_child == true
    end)
    return ok and owned == true
  end

  local function update_local_border()
    if not (popup and popup.border and mem_features) then
      return
    end
    local reviewing = mem_features.details and mem_features.details.reviewing
    local bottom
    if reviewing then
      bottom = " j/k 选择 | r 恢复/撤回 | e 手改 | d 停用 | Enter 回正文 | Esc 恢复位置 | C-s 不可填入 "
    else
      bottom = " Enter 确认 | C-s 填入 | gm 核对 | gz 列表 | gr 手改 | ? 帮助 "
    end
    pcall(popup.border.set_text, popup.border, "bottom", bottom, "center")
  end

  local check_external_focus_leave
  mem_features = attach_memory_features({
    bufnr = popup.bufnr,
    winid = popup.winid,
    parent_popup = popup,
    opts = opts,
    on_review_changed = function()
      update_local_border()
    end,
    on_external_leave = function()
      check_external_focus_leave()
    end,
  })
  update_local_border()
  if #mem_features.controller:get_hits() > 0 then
    vim.keymap.set("n", "gm", enter_review, { buffer = popup.bufnr, nowait = true, silent = true })
    vim.keymap.set("n", "gz", toggle_details, { buffer = popup.bufnr, nowait = true, silent = true })
    vim.keymap.set("n", "r", restore_at_cursor, { buffer = popup.bufnr, nowait = true, silent = true })
  end

  -- Record the tabpage where popup is located, to determine if it's a cross-tab switch
  local popup_tabpage = vim.api.nvim_win_get_tabpage(popup.winid)

  check_external_focus_leave = function()
    vim.schedule(function()
      -- Check if popup is still valid
      if closed or not popup.winid or not vim.api.nvim_win_is_valid(popup.winid) then
        return
      end
      local current_win = vim.api.nvim_get_current_win()
      if current_win == popup.winid or is_internal_window(current_win) then
        return
      end
      -- Only close popup when switching buffers within the same tabpage
      -- If cross-tabpage switch, keep popup (user might switch back)
      local current_tabpage = vim.api.nvim_get_current_tabpage()
      if current_tabpage == popup_tabpage then
        close("bufleave")
      end
    end)
  end
  popup:on(event.BufLeave, check_external_focus_leave)
  pcall(vim.api.nvim_create_autocmd, "WinLeave", {
    buffer = popup.bufnr,
    callback = check_external_focus_leave,
  })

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
    get_controller = function()
      return controller()
    end,
    get_details = function()
      return mem_features and mem_features.details or nil
    end,
    get_details_winid = function()
      local d = mem_features and mem_features.details or nil
      return d and d.winid or nil
    end,
    get_excluded_edits = function()
      local ctrl = controller()
      return ctrl and ctrl:get_excluded_edits() or {}
    end,
    get_hits = function()
      local ctrl = controller()
      return ctrl and ctrl:get_hits() or {}
    end,
    get_candidates = function()
      local ctrl = controller()
      return ctrl and ctrl:get_candidates() or {}
    end,
    set_candidates = function(candidates, reason)
      local ctrl = controller()
      if ctrl then
        ctrl:set_candidates(candidates, reason)
      end
    end,
    enter_review = enter_review,
    toggle_details = toggle_details,
    focus_body = function()
      if not closed and popup.winid and vim.api.nvim_win_is_valid(popup.winid) then
        vim.api.nvim_set_current_win(popup.winid)
      end
    end,
    _apply_format = apply_format,
    _undo_format = undo_format,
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
  local mem_features = nil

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
      if loc and not is_ssh_tty_target(target) and loc.kind ~= "ssh_tty" then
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
    if agent ~= "" and (not is_ssh_tty_target(target) or not base:lower():find(agent:lower(), 1, true)) then
      parts[#parts + 1] = agent
    end
    local sid = short_session(target.session_id)
    if sid ~= "" and (not is_ssh_tty_target(target) or not base:find(sid, 1, true)) then
      parts[#parts + 1] = sid
    end
    return table.concat(parts, " · ")
  end

  local function actions_bottom_hint(target)
    local actions, why = target_action_info(target)
    local submit_hint = actions.submit and "Enter 提交" or "Enter 提交不可用"
    local fill_hint = actions.fill and "C-s 填入" or "C-s 填入不可用"
    local refresh_hint = is_ssh_tty_target(target) and "f 刷新状态" or "f 重闪"
    if not actions.submit and not actions.fill then
      local reason = tostring(why or "no_verified_action")
      if #reason > 24 then
        reason = reason:sub(1, 24) .. "…"
      end
      return " 仅诊断（动作已禁用：" .. reason .. "） | Tab 切换目标 | " .. refresh_hint .. " | y 复制 | p 润色 | q 取消 "
    end
    local parts = { submit_hint, fill_hint, "Tab 切换目标", refresh_hint, "y 复制", "p 润色", "q 取消" }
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
    if info.metadata_only or is_ssh_tty_target(selected_target) then
      if info.status == "ok" then
        if info.foreground == false then
          return " [元数据 · 后台暂停]"
        end
        return " [元数据预览]"
      elseif info.status == "backgrounded" then
        return " [后台暂停]"
      elseif info.status == "offline" then
        return " [远端离线]"
      elseif info.status == "unregistered" then
        return " [未注册]"
      elseif info.status == "identity_stale" or info.status == "missing" then
        return " [身份已变化]"
      elseif info.status == "capability_blocked" then
        return " [能力受限]"
      elseif info.status == "upgrade_required" then
        return " [需升级远端]"
      elseif info.status == "error" then
        return " [状态查询失败]"
      end
      return " [元数据预览]"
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
    local reviewing = mem_features and mem_features.details and mem_features.details.reviewing
    if reviewing then
      border_bottom = " 核对: j/k 选择 | r 恢复/撤回 | e 手改 | d 停用 | Enter 回正文 | Esc 恢复位置 | C-s 不可填入 "
    elseif state == "pending" then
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
    if mem_features then
      pcall(mem_features.cleanup)
      mem_features = nil
    end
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
    if (res.metadata_only or is_ssh_tty_target(selected_target)) then
      if res.status == "ok" then
        return
      elseif res.status == "backgrounded" then
        notify.info("目标暂时在后台，切回该 SSH 终端前台后可发送")
        return
      elseif res.status == "offline" then
        notify.warn("远端 Hub 离线或主机不可达：请检查远端接收服务")
        return
      elseif res.status == "unregistered" then
        notify.warn("目标未在远端 Hub 注册：请确认接收插件/扩展已加载")
        return
      end
    end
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

    if mem_features and mem_features.sync_before_exit then
      mem_features.sync_before_exit()
    end
    if type(opts.on_before_accept) == "function" then
      pcall(opts.on_before_accept, final_text)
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
            "pane_id", "pane_tty", "tty", "attached", "visible", "hidden_reason", "window_index", "pane_index" }) do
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

  local check_remote_focus_leave
  mem_features = attach_memory_features({
    bufnr = popup.bufnr,
    winid = popup.winid,
    parent_popup = popup,
    opts = opts,
    can_edit = function()
      return state ~= "sending"
    end,
    on_review_changed = function()
      update_border()
    end,
    on_external_leave = function()
      check_remote_focus_leave()
    end,
  })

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
  local function remote_controller()
    return mem_features and mem_features.controller or nil
  end

  local function remote_suggestion_menu()
    local ctrl = remote_controller()
    if not ctrl then
      notify.info("没有可用建议")
      return
    end
    local candidates = ctrl:active_suggestions()
    if #candidates == 0 then
      notify.info("没有可用建议")
      return
    end
    vim.ui.select(candidates, {
      prompt = "选择建议",
      format_item = function(hit)
        return string.format("#%d  %s → %s", hit.ordinal, hit.source, hit.target)
      end,
    }, function(hit)
      if not hit or closed then
        return
      end
      vim.ui.select({ "总是采纳（写入记忆规则）", "仅本次采纳", "拒绝该建议" }, {
        prompt = string.format("%s → %s", hit.source, hit.target),
      }, function(action_choice)
        if not action_choice or closed then
          return
        end
        if action_choice:find("总是") or action_choice:find("仅本次") then
          local ok, original, orig_start, orig_end = ctrl:apply_suggestion(hit, hit.target)
          if not ok then
            return
          end
          if opts.on_excluded_edit then
            pcall(opts.on_excluded_edit, orig_start, orig_end, hit.target, original)
          end
          if opts.on_suggestion then
            pcall(opts.on_suggestion, hit.suggestion or hit,
              action_choice:find("总是") and "accept_always" or "accept_once")
          end
        else
          ctrl:reject_suggestion(hit)
          if opts.on_suggestion then
            pcall(opts.on_suggestion, hit.suggestion or hit, "reject")
          end
        end
      end)
    end)
  end

  if mem_features and #mem_features.controller:get_hits() > 0 then
    vim.keymap.set("n", "gm", function()
      local ctrl = remote_controller()
      if ctrl then
        ctrl:enter_review()
      end
    end, { buffer = popup.bufnr, nowait = true, silent = true })
    vim.keymap.set("n", "gz", function()
      if mem_features then
        mem_features.details:toggle()
      end
    end, { buffer = popup.bufnr, nowait = true, silent = true })
    vim.keymap.set("n", "r", function()
      local ctrl = remote_controller()
      if ctrl then
        ctrl:restore_at_cursor()
      end
    end, { buffer = popup.bufnr, nowait = true, silent = true })
  end
  vim.keymap.set("n", "gr", function()
    local ctrl = remote_controller()
    if ctrl then
      ctrl:request_preview()
    end
  end, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "gs", remote_suggestion_menu, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "?", function()
    local ctrl = remote_controller()
    if ctrl then
      vim.api.nvim_echo({ { ctrl:help_text() .. " | Tab: 切换目标 | f: 重闪", "Normal" } }, false, {})
    else
      vim.api.nvim_echo({ {
        "Enter: submit, Ctrl-s: fill, Tab: cycle target, f: flash, y: copy, p: polish, q: cancel",
        "Normal",
      } }, false, {})
    end
  end, { buffer = popup.bufnr, nowait = true, silent = true })

  local popup_tabpage = vim.api.nvim_win_get_tabpage(popup.winid)
  local function is_internal_remote_window(win)
    if not win or not vim.api.nvim_win_is_valid(win) then
      return false
    end
    if mem_features and mem_features.details:is_own_window(win) then
      return true
    end
    local ok, owned = pcall(function()
      return vim.w[win].s2t_owned_child == true
    end)
    return ok and owned == true
  end
  check_remote_focus_leave = function()
    vim.schedule(function()
      if not is_alive() then
        return
      end
      local current_win = vim.api.nvim_get_current_win()
      if current_win == winid or is_internal_remote_window(current_win) then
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
  end
  popup:on(event.BufLeave, check_remote_focus_leave)
  pcall(vim.api.nvim_create_autocmd, "WinLeave", {
    buffer = popup.bufnr,
    callback = check_remote_focus_leave,
  })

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
    get_controller = function()
      return mem_features and mem_features.controller or nil
    end,
    get_details = function()
      return mem_features and mem_features.details or nil
    end,
    get_details_winid = function()
      local d = mem_features and mem_features.details or nil
      return d and d.winid or nil
    end,
    get_excluded_edits = function()
      local ctrl = mem_features and mem_features.controller or nil
      return ctrl and ctrl:get_excluded_edits() or {}
    end,
    get_hits = function()
      local ctrl = mem_features and mem_features.controller or nil
      return ctrl and ctrl:get_hits() or {}
    end,
    get_candidates = function()
      local ctrl = mem_features and mem_features.controller or nil
      return ctrl and ctrl:get_candidates() or {}
    end,
    set_candidates = function(candidates, reason)
      local ctrl = mem_features and mem_features.controller or nil
      if ctrl then
        ctrl:set_candidates(candidates, reason)
      end
    end,
    focus_body = function()
      if is_alive() and winid and vim.api.nvim_win_is_valid(winid) then
        vim.api.nvim_set_current_win(winid)
      end
    end,
  }
end

return M
