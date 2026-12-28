local support = dofile("tests/support.lua")
assert(support.ensure_nui(), "nui.nvim is required for confirm integration tests")
support.configure({ output = { cmux = { enabled = false, dispatch_timeout_ms = 300 } } })

local real_dispatch = require("s2t.output.dispatch")
local dispatch_validate_text = real_dispatch.validate_text

local function settle(ms)
  vim.wait(ms or 40, function() return false end)
end

local function keys(seq)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(seq, true, false, true), "x", false)
end

local function focus(handle)
  if handle and handle.winid and vim.api.nvim_win_is_valid(handle.winid) then
    vim.api.nvim_set_current_win(handle.winid)
  end
end

local function make_candidate(id, label, agent)
  local short = id:gsub("%-", ""):sub(1, 8)
  return {
    surface_id = id,
    workspace_id = "ws-" .. short,
    surface_title = label,
    workspace_title = "S2T Test",
    short_id = short,
    label = "S2T Test · " .. label .. " · " .. short,
    visible = true,
    agent = agent or "claude",
    session_id = "sess-" .. short,
    version = 1,
  }
end

local function make_fake_dispatch()
  local fd = {
    requests = {},
    revoked = {},
    validate_text = dispatch_validate_text,
  }
  function fd.request(opts, cb)
    local id = "req-" .. tostring(#fd.requests + 1)
    local item = { id = id, opts = opts, cb = cb }
    table.insert(fd.requests, item)
    return { request_id = id, state = "sending" }
  end
  function fd.respond(index, result)
    local item = assert(fd.requests[index], "missing fake dispatch request " .. tostring(index))
    local payload = vim.tbl_extend("force", {
      request_id = item.id,
      target_version = item.opts.target.version,
      action = item.opts.action,
      definite = true,
      elapsed_ms = 1,
    }, result)
    if payload.ok == nil then
      payload.ok = payload.status == "filled" or payload.status == "submitted"
    end
    item.cb(payload)
  end
  function fd.revoke_tab(tabpage)
    table.insert(fd.revoked, tabpage)
  end
  function fd.reset() end
  return fd
end

local function make_fake_target(candidates)
  local ft = {
    candidates = candidates or {},
    preview_calls = {},
    list_calls = 0,
    auto_preview = true,
    preview_override = nil,
  }
  function ft.preview(target, opts, cb)
    local call = { target = vim.deepcopy(target), opts = opts, cb = cb }
    table.insert(ft.preview_calls, call)
    if ft.auto_preview then
      vim.schedule(function()
        if ft.preview_override then
          cb(ft.preview_override(target, opts))
          return
        end
        cb({
          status = "ok",
          visible = true,
          flashed = true,
          label = target.label,
          target = vim.deepcopy(target),
        })
      end)
    end
  end
  function ft.list_candidates(opts, cb)
    ft.list_calls = ft.list_calls + 1
    vim.schedule(function()
      cb({ ok = true, candidates = vim.deepcopy(ft.candidates) })
    end)
  end
  return ft
end

local function complete_preview(call, result)
  assert(call and call.cb, "missing preview call")
  result = result or {
    status = "ok",
    visible = true,
    flashed = true,
    label = call.target.label,
    target = vim.deepcopy(call.target),
  }
  call.cb(result)
end

local function open_remote(opts)
  local fd = opts.dispatch or make_fake_dispatch()
  local ft = opts.target_mod or make_fake_target(opts.candidates or {})
  local events = { results = {}, cancels = 0, polishes = {} }
  local handle = require("s2t.ui.nui.confirm").open({
    text = opts.text or "hello",
    enter = opts.enter ~= false,
    deps = { target = ft, dispatch = fd },
    remote = {
      target = opts.target,
      tabpage = vim.api.nvim_get_current_tabpage(),
      on_result = function(result, action, text)
        table.insert(events.results, { result = result, action = action, text = text })
      end,
      on_cancel = function()
        events.cancels = events.cancels + 1
      end,
      on_polish = function(text, selected)
        table.insert(events.polishes, { text = text, target = selected })
      end,
    },
  })
  return handle, fd, ft, events
end

local function close_if_alive(handle)
  if handle and handle.is_alive and handle.is_alive() then
    pcall(handle.close)
  end
end

local function main()
  local notify_messages, restore_notify = support.capture_notify()
  local t1 = make_candidate("cccc0001-0000-4000-8000-000000000011", "Claude Code", "claude")
  local t2 = make_candidate("dddd0002-0000-4000-8000-000000000012", "Codex", "codex")
  local t3 = make_candidate("eeee0003-0000-4000-8000-000000000013", "Pi Terminal", "unknown")

  local ok, err = xpcall(function()
    -- Scenario B: rapid Tab switching coalesces preview; stale first preview callback is ignored.
    local ft = make_fake_target({ t1, t2, t3 })
    ft.auto_preview = false
    local fd = make_fake_dispatch()
    local handle, _, _, events = open_remote({
      text = "rapid switch text",
      target = t1,
      dispatch = fd,
      target_mod = ft,
    })
    assert(handle and handle.is_alive(), "rapid confirm opened")
    focus(handle)
    support.wait(function() return #ft.preview_calls >= 1 end, 1000)
    support.wait(function() return ft.list_calls >= 1 end, 1000)
    settle(30)
    local first_preview = ft.preview_calls[1]
    support.eq(first_preview.target.surface_id, t1.surface_id, "initial preview target")
    -- Two Tab presses in one input sequence, before any preview timer fires.
    keys("<Tab><Tab>")
    support.wait(function() return #ft.preview_calls >= 2 end, 1000)
    settle(40)
    support.eq(#ft.preview_calls, 2, "rapid Tab previews coalesced")
    support.eq(ft.preview_calls[2].target.surface_id, t3.surface_id, "coalesced preview targets final selection")
    support.eq(handle.get_target().surface_id, t3.surface_id, "selected target is final Tab target")
    support.truthy(handle.get_border_text().top:find(t3.short_id, 1, true), "border shows final target")
    complete_preview(ft.preview_calls[2])
    settle(20)
    -- First preview returns last; must be ignored.
    complete_preview(first_preview)
    settle(20)
    support.eq(handle.get_target().surface_id, t3.surface_id, "late preview does not change target")
    support.truthy(handle.get_border_text().top:find(t3.short_id, 1, true), "late preview does not change label")
    support.truthy(not handle.get_border_text().top:find(t1.short_id, 1, true), "stale target label not shown")
    keys("<CR>")
    support.wait(function() return #fd.requests == 1 end, 1000)
    support.eq(fd.requests[1].opts.target.surface_id, t3.surface_id, "send target matches visible selected target")
    support.eq(fd.requests[1].opts.text, "rapid switch text", "send text exact")
    support.eq(fd.requests[1].opts.action, "submit", "normal Enter submits")
    fd.respond(1, { ok = true, status = "submitted" })
    support.wait(function() return handle.get_state() == "submitted" end, 1000)
    support.wait(function() return not handle.is_alive() end, 1000)
    support.eq(#events.results, 1, "on_result called once")

    -- Scenario C: edit newline, copy, reflash, cancel, and closed-tab callbacks never deliver.
    ft = make_fake_target({ t1, t2, t3 })
    fd = make_fake_dispatch()
    local h2, _, _, ev2 = open_remote({
      text = "line1",
      target = t1,
      dispatch = fd,
      target_mod = ft,
    })
    focus(h2)
    support.wait(function() return #ft.preview_calls >= 1 end, 1000)
    complete_preview(ft.preview_calls[1])
    settle(30)
    keys("iPRE<CR>POST<Esc>")
    settle(30)
    support.eq(h2.get_buf_text(), "PRE\nPOSTline1", "insert mode Enter preserves newline")
    support.eq(#fd.requests, 0, "editing did not dispatch")
    local preview_before_f = #ft.preview_calls
    keys("f")
    support.wait(function() return #ft.preview_calls > preview_before_f end, 1000)
    support.eq(#fd.requests, 0, "reflash f did not dispatch")
    complete_preview(ft.preview_calls[#ft.preview_calls])
    settle(20)
    keys("y")
    settle(30)
    support.eq(vim.fn.getreg("+"), "PRE\nPOSTline1", "copy y copies final text")
    support.eq(#fd.requests, 0, "copy y did not dispatch")
    support.truthy(h2.is_alive(), "copy keeps confirm open")
    keys("q")
    support.wait(function() return not h2.is_alive() end, 1000)
    support.wait(function() return ev2.cancels == 1 end, 1000)
    support.eq(ev2.cancels, 1, "q cancels without dispatch")
    support.eq(#fd.requests, 0, "cancel produced zero dispatch")

    -- Callback arriving after tabpage closed is ignored and never dispatches.
    local orig_tab = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabnew")
    local temp_tab = vim.api.nvim_get_current_tabpage()
    local ft_close = make_fake_target({ t1, t2 })
    ft_close.auto_preview = false
    local fd_close = make_fake_dispatch()
    local h_close = open_remote({
      text = "closed tab text",
      target = t1,
      dispatch = fd_close,
      target_mod = ft_close,
    })
    focus(h_close)
    support.wait(function() return #ft_close.preview_calls >= 1 end, 1000)
    local held_call = ft_close.preview_calls[1]
    support.wait(function() return ft_close.list_calls >= 1 end, 1000)
    settle(20)
    support.eq(h_close.is_alive(), true, "confirm alive before closing its tab")
    vim.api.nvim_set_current_tabpage(temp_tab)
    vim.cmd("tabclose")
    support.eq(vim.api.nvim_tabpage_is_valid(temp_tab), false, "confirm tab closed")
    support.eq(vim.api.nvim_get_current_tabpage(), orig_tab, "returned to original tab")
    support.eq(h_close.is_alive(), false, "confirm dead after tab close")
    settle(20)
    local cb_ok, cb_err = pcall(function()
      complete_preview(held_call)
    end)
    support.eq(cb_ok, true, "callback after close does not error: " .. tostring(cb_err))
    settle(30)
    support.eq(#fd_close.requests, 0, "callback after tab close never dispatched")
    support.eq(#fd_close.requests, 0, "closed-tab confirm has zero delivery")

    -- Scenario D: forced send failure retains text/target/origin cursor and locks duplicate confirm.
    vim.cmd("enew!")
    local origin_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(origin_buf, 0, -1, false, { "origin one", "origin two" })
    vim.api.nvim_win_set_cursor(0, { 2, 3 })
    local origin_win = vim.api.nvim_get_current_win()
    local ft_fail = make_fake_target({ t1, t2 })
    local fd_fail = make_fake_dispatch()
    local h_fail, _, _, ev_fail = open_remote({
      text = "final draft text",
      target = t1,
      dispatch = fd_fail,
      target_mod = ft_fail,
    })
    focus(h_fail)
    support.wait(function() return #ft_fail.preview_calls >= 1 end, 1000)
    complete_preview(ft_fail.preview_calls[1])
    settle(30)
    keys("<CR>")
    support.wait(function() return #fd_fail.requests == 1 end, 1000)
    support.eq(h_fail.get_state(), "sending", "state sending after Enter")
    support.eq(vim.api.nvim_get_option_value("modifiable", { buf = h_fail.bufnr }), false,
      "buffer frozen while sending")
    support.truthy(h_fail.get_border_text().top:find("发送中", 1, true), "border shows sending")
    -- Duplicate Enter during sending is suppressed.
    keys("<CR>")
    settle(30)
    support.eq(#fd_fail.requests, 1, "duplicate Enter during sending suppressed")
    -- Tab during sending cannot retarget.
    keys("<Tab>")
    settle(30)
    support.eq(h_fail.get_target().surface_id, t1.surface_id, "Tab disabled during sending")
    -- Fail explicitly.
    fd_fail.respond(1, {
      ok = false,
      status = "failed",
      definite = true,
      code = "rejected",
      message = "目标拒绝写入",
    })
    support.wait(function() return h_fail.get_state() == "failed" end, 1000)
    support.truthy(h_fail.is_alive(), "popup stays open after failure")
    support.eq(h_fail.get_buf_text(), "final draft text", "failure retains final text")
    support.eq(h_fail.get_target().surface_id, t1.surface_id, "failure retains target")
    support.eq(vim.api.nvim_get_option_value("modifiable", { buf = h_fail.bufnr }), true,
      "failure unlocks buffer")
    support.truthy(h_fail.get_border_text().top:find("失败", 1, true), "border shows failed state")
    support.eq(vim.api.nvim_buf_get_lines(origin_buf, 0, -1, false)[1], "origin one",
      "failure leaves origin buffer unchanged")
    support.eq(vim.api.nvim_win_get_cursor(origin_win)[1], 2, "failure leaves origin cursor line unchanged")
    support.eq(vim.api.nvim_win_get_cursor(origin_win)[2], 3, "failure leaves origin cursor column unchanged")
    local saw_fail_notify = false
    for _, m in ipairs(notify_messages) do
      if m.msg:find("发送失败", 1, true) then saw_fail_notify = true end
    end
    support.truthy(saw_fail_notify, "failure notification shown")
    -- Definite rejection allows corrected retry.
    keys("<CR>")
    support.wait(function() return #fd_fail.requests == 2 end, 1000)
    fd_fail.respond(2, { ok = true, status = "submitted" })
    support.wait(function() return h_fail.get_state() == "submitted" end, 1000)
    support.wait(function() return not h_fail.is_alive() end, 1000)
    support.eq(#ev_fail.results, 2, "both result callbacks delivered")

    -- Scenario E: remote Ctrl-S in insert mode fills only, success flashes again.
    local ft_fill = make_fake_target({ t1, t2 })
    local fd_fill = make_fake_dispatch()
    local h_fill, _, _, ev_fill = open_remote({
      text = "多行\n文本\\n",
      target = t1,
      dispatch = fd_fill,
      target_mod = ft_fill,
    })
    focus(h_fill)
    support.wait(function() return #ft_fill.preview_calls >= 1 end, 1000)
    complete_preview(ft_fill.preview_calls[1])
    settle(30)
    local previews_before_success = #ft_fill.preview_calls
    keys("i<C-s>")
    support.wait(function() return #fd_fill.requests == 1 end, 1000)
    support.eq(fd_fill.requests[1].opts.action, "fill", "Ctrl-S in insert mode requests fill")
    support.eq(fd_fill.requests[1].opts.text, "多行\n文本\\n", "Ctrl-S text exact")
    fd_fill.respond(1, { ok = true, status = "filled" })
    support.wait(function() return h_fill.get_state() == "filled" end, 1000)
    support.wait(function() return not h_fill.is_alive() end, 1000)
    support.wait(function() return #ft_fill.preview_calls > previews_before_success end, 1000)
    support.eq(ev_fill.results[1].action, "fill", "on_result fill action")
    support.eq(ev_fill.results[1].result.status, "filled", "filled result status")

    -- Scenario F: hidden target and flash failure explicitly warned with border markers.
    local ft_hidden = make_fake_target({ t1, t2 })
    ft_hidden.preview_override = function(target)
      return {
        status = "hidden",
        visible = false,
        flashed = false,
        reason = "workspace_hidden",
        label = target.label,
        target = target,
      }
    end
    local h_hidden = open_remote({ text = "hidden", target = t1, target_mod = ft_hidden })
    support.wait(function() return h_hidden.get_border_text().top:find("隐藏", 1, true) ~= nil end, 1000)
    support.truthy(h_hidden.get_border_text().top:find("工作区未选中", 1, true), "hidden reason in border")
    close_if_alive(h_hidden)
    local ft_flashfail = make_fake_target({ t1, t2 })
    ft_flashfail.preview_override = function(target)
      return {
        status = "ok",
        visible = true,
        flashed = false,
        flash_failed = true,
        flash_error = "flash_failed",
        label = target.label,
        target = target,
      }
    end
    local h_flashfail = open_remote({ text = "flashfail", target = t1, target_mod = ft_flashfail })
    support.wait(function() return h_flashfail.get_border_text().top:find("闪烁失败", 1, true) ~= nil end, 1000)
    close_if_alive(h_flashfail)
    local saw_hidden_warn, saw_flash_warn = false, false
    for _, m in ipairs(notify_messages) do
      if m.msg:find("目标不可见", 1, true) then saw_hidden_warn = true end
      if m.msg:find("目标闪烁失败", 1, true) then saw_flash_warn = true end
    end
    support.truthy(saw_hidden_warn, "hidden target warning explicit")
    support.truthy(saw_flash_warn, "flash failure warning explicit")

    -- Scenario F2: target becomes busy / has draft / hidden after online preview;
    -- confirmation keeps original text and never retries or sends.
    for _, reject_case in ipairs({
      { code = "busy", message = "目标忙碌、对话进行中或等待授权，已拒绝写入", label = "busy" },
      { code = "draft_present", message = "目标输入框已有草稿，已拒绝覆盖", label = "draft" },
    }) do
      local ft_rej = make_fake_target({ t1, t2 })
      local fd_rej = make_fake_dispatch()
      local text_rej = "retain on " .. reject_case.label .. " 中文"
      local h_rej = open_remote({
        text = text_rej, target = t1, dispatch = fd_rej, target_mod = ft_rej,
      })
      focus(h_rej)
      support.wait(function() return #ft_rej.preview_calls >= 1 end, 1000)
      complete_preview(ft_rej.preview_calls[1])
      settle(30)
      keys("<CR>")
      support.wait(function() return #fd_rej.requests == 1 end, 1000)
      fd_rej.respond(1, {
        ok = false, status = "failed", definite = true,
        code = reject_case.code, message = reject_case.message,
      })
      support.wait(function() return h_rej.get_state() == "failed" end, 1000)
      support.eq(h_rej.get_buf_text(), text_rej, reject_case.label .. " rejection keeps original text")
      support.eq(#fd_rej.requests, 1, reject_case.label .. " rejection does not auto-retry")
      settle(40)
      support.eq(#fd_rej.requests, 1, reject_case.label .. " rejection remains single request")
      support.truthy(h_rej.is_alive(), reject_case.label .. " confirmation stays open after rejection")
      close_if_alive(h_rej)
    end
    -- Online preview then target becomes hidden before submit: block send, retain text.
    local ft_became_hidden = make_fake_target({ t1, t2 })
    local fd_hidden = make_fake_dispatch()
    local hidden_text = "online then hidden text 保留"
    local h_bh = open_remote({
      text = hidden_text, target = t1, dispatch = fd_hidden, target_mod = ft_became_hidden,
    })
    focus(h_bh)
    support.wait(function() return #ft_became_hidden.preview_calls >= 1 end, 1000)
    complete_preview(ft_became_hidden.preview_calls[1])
    settle(30)
    support.truthy(h_bh.get_border_text().top:find("可见", 1, true) ~= nil, "initially visible preview")
    ft_became_hidden.preview_override = function(target)
      return {
        status = "hidden", visible = false, flashed = false,
        reason = "workspace_hidden", label = target.label, target = target,
      }
    end
    keys("f")
    support.wait(function()
      return h_bh.get_border_text().top:find("隐藏", 1, true) ~= nil
    end, 1500)
    keys("<CR>")
    support.wait(function() return h_bh.get_state() == "failed" end, 1000)
    settle(40)
    support.eq(#fd_hidden.requests, 0, "hidden target blocked before dispatch")
    support.eq(h_bh.get_buf_text(), hidden_text, "hidden rejection keeps original text")
    support.truthy(h_bh.is_alive(), "hidden failure keeps confirm open")
    close_if_alive(h_bh)

    -- Scenario G: local mode keeps original Enter / Ctrl-S / insert Enter / q behavior.
    local accepts, cancels = {}, 0
    local lh = require("s2t.ui.nui.confirm").open({
      title=" Local ",
      text="local text",
      enter=true,
      on_accept=function(text) table.insert(accepts, text) end,
      on_cancel=function() cancels = cancels + 1 end,
    })
    focus(lh)
    keys("<CR>")
    support.wait(function() return #accepts == 1 end, 1000)
    support.eq(accepts[1], "local text", "local Enter accepts text")
    support.eq(cancels, 0, "local Enter no cancel")
    lh = require("s2t.ui.nui.confirm").open({
      title=" Local ", text="local ctrl-s", enter=true,
      on_accept=function(text) table.insert(accepts, text) end,
      on_cancel=function() cancels = cancels + 1 end,
    })
    focus(lh)
    keys("<C-s>")
    support.wait(function() return #accepts == 2 end, 1000)
    support.eq(accepts[2], "local ctrl-s", "local normal Ctrl-S accepts text")
    lh = require("s2t.ui.nui.confirm").open({
      title=" Local ", text="local insert ctrl-s", enter=true,
      on_accept=function(text) table.insert(accepts, text) end,
      on_cancel=function() cancels = cancels + 1 end,
    })
    focus(lh)
    keys("i<C-s>")
    support.wait(function() return #accepts == 3 end, 1000)
    support.eq(accepts[3], "local insert ctrl-s", "local insert Ctrl-S accepts text")
    lh = require("s2t.ui.nui.confirm").open({
      title=" Local ", text="X", enter=true,
      on_accept=function(text) table.insert(accepts, text) end,
      on_cancel=function() cancels = cancels + 1 end,
    })
    focus(lh)
    keys("iA<CR>B<Esc>")
    settle(30)
    support.eq(#accepts, 3, "local insert Enter does not accept")
    local local_buf_text = table.concat(vim.api.nvim_buf_get_lines(lh.bufnr, 0, -1, false), "\n")
    support.eq(local_buf_text, "A\nBX", "local insert Enter preserves newline")
    keys("q")
    support.wait(function() return cancels == 1 end, 1000)
    support.eq(#accepts, 3, "local q cancels without accept")

    -- Scenario E2: accepted result is a separate state: retains text/target, blocks
    -- repeat Enter, and only dispatches after editing text with explicit ack.
    local ft_acc = make_fake_target({ t1, t2 })
    local fd_acc = make_fake_dispatch()
    local h_acc, _, _, ev_acc = open_remote({
      text = "accepted text", target = t1, dispatch = fd_acc, target_mod = ft_acc,
    })
    focus(h_acc)
    support.wait(function() return #ft_acc.preview_calls >= 1 end, 1000)
    complete_preview(ft_acc.preview_calls[1])
    settle(30)
    keys("<CR>")
    support.wait(function() return #fd_acc.requests == 1 end, 1000)
    fd_acc.respond(1, {
      ok = false, status = "accepted", definite = false, code = "accepted",
      message = "目标已受理但未确认完成，请先核对接收端；禁止自动重发",
    })
    support.wait(function() return h_acc.get_state() == "accepted" end, 1000)
    support.eq(h_acc.get_buf_text(), "accepted text", "accepted retains text")
    support.eq(h_acc.get_target().surface_id, t1.surface_id, "accepted retains target")
    support.truthy(h_acc.is_alive(), "accepted popup stays open")
    support.truthy(h_acc.get_border_text().top:find("已受理", 1, true), "border shows accepted")
    support.truthy(h_acc.get_border_text().bottom:find("禁止自动重发", 1, true),
      "accepted border warns no auto resend")
    keys("<CR>")
    settle(40)
    support.eq(#fd_acc.requests, 1, "repeat Enter while accepted is blocked")
    support.truthy(#notify_messages > 0, "notifications recorded for accepted")
    keys("i!<Esc>")
    vim.api.nvim_exec_autocmds("TextChangedI", { buffer = h_acc.bufnr })
    support.wait(function() return h_acc.get_state() == "pending" end, 1000)
    keys("<CR>")
    support.wait(function() return #fd_acc.requests == 2 end, 1000)
    support.eq(fd_acc.requests[2].opts.acknowledge_unknown, true,
      "edited text after accepted requires explicit ack flag")
    fd_acc.respond(2, { ok = true, status = "submitted" })
    support.wait(function() return h_acc.get_state() == "submitted" end, 1000)
    support.wait(function() return not h_acc.is_alive() end, 1000)
    support.eq(ev_acc.results[1].result.status, "accepted", "on_result received accepted status")

    -- Scenario E2b: a pre-existing review lock rejects a new request locally; the popup
    -- reports that this request was not sent, keeps text/target, and only resends after
    -- editing the text with explicit ack.
    for _, prior_case in ipairs({
      { code = "unknown_requires_review", status = "unknown", state = "unknown",
        message = "结果未知，请先核对接收端；禁止自动重试" },
      { code = "accepted_requires_review", status = "accepted", state = "accepted",
        message = "目标已受理待核对，请先核对接收端；禁止自动重发" },
    }) do
      local ft_lock = make_fake_target({ t1, t2 })
      local fd_lock = make_fake_dispatch()
      local lock_text = "new text blocked by prior " .. prior_case.code
      local h_lock = open_remote({
        text = lock_text, target = t1, dispatch = fd_lock, target_mod = ft_lock,
      })
      focus(h_lock)
      support.wait(function() return #ft_lock.preview_calls >= 1 end, 1000)
      complete_preview(ft_lock.preview_calls[1])
      settle(30)
      keys("<CR>")
      support.wait(function() return #fd_lock.requests == 1 end, 1000)
      fd_lock.respond(1, {
        ok = false, status = prior_case.status, definite = false,
        code = prior_case.code, message = prior_case.message,
      })
      support.wait(function() return h_lock.get_state() == prior_case.state end, 1000)
      support.eq(h_lock.get_buf_text(), lock_text, prior_case.code .. " retains current text")
      support.truthy(h_lock.is_alive(), prior_case.code .. " popup stays open")
      support.truthy(tostring(h_lock.get_failure_reason()):find("本次未发送", 1, true) ~= nil,
        prior_case.code .. " reason says current request not sent")
      support.truthy(h_lock.get_border_text().bottom:find("本次未发送", 1, true) ~= nil,
        prior_case.code .. " border says current request not sent")
      keys("<CR>")
      settle(40)
      support.eq(#fd_lock.requests, 1, prior_case.code .. " repeat confirm blocked")
      keys("i!<Esc>")
      vim.api.nvim_exec_autocmds("TextChangedI", { buffer = h_lock.bufnr })
      support.wait(function() return h_lock.get_state() == "pending" end, 1000)
      keys("<CR>")
      support.wait(function() return #fd_lock.requests == 2 end, 1000)
      support.eq(fd_lock.requests[2].opts.acknowledge_unknown, true,
        prior_case.code .. " explicit edit ack required for resend")
      fd_lock.respond(2, { ok = true, status = "submitted" })
      support.wait(function() return h_lock.get_state() == "submitted" end, 1000)
      support.wait(function() return not h_lock.is_alive() end, 1000)
    end

    -- Scenario E3: disabled action is refused in Lua before dispatch and shown in border.
    local t_fill_only = make_candidate("ffff0004-0000-4000-8000-000000000014", "OMP", "omp")
    t_fill_only.session_id = "native-omp-14"
    t_fill_only.generation = 4
    t_fill_only.actions = { fill = true, submit = false }
    local ft_cap = make_fake_target({ t_fill_only })
    local fd_cap = make_fake_dispatch()
    local h_cap = open_remote({
      text = "only fill", target = t_fill_only, dispatch = fd_cap, target_mod = ft_cap,
    })
    focus(h_cap)
    support.wait(function() return #ft_cap.preview_calls >= 1 end, 1000)
    complete_preview(ft_cap.preview_calls[1])
    settle(30)
    support.truthy(h_cap.get_border_text().top:find("omp", 1, true),
      "confirm shows client identity")
    support.truthy(h_cap.get_border_text().top:find("nativeom", 1, true)
      or h_cap.get_border_text().top:find("native", 1, true), "confirm shows short session id")
    support.truthy(h_cap.get_border_text().bottom:find("Enter 提交不可用", 1, true),
      "confirm border shows disabled submit action")
    keys("<CR>")
    support.wait(function() return h_cap.get_state() == "failed" end, 1000)
    settle(30)
    support.eq(#fd_cap.requests, 0, "disabled submit never dispatched")
    support.eq(h_cap.get_buf_text(), "only fill", "disabled action retains text")
    support.truthy(h_cap.is_alive(), "disabled action keeps popup open")
    close_if_alive(h_cap)
    local ft_cap_fill = make_fake_target({ t_fill_only })
    local fd_cap_fill = make_fake_dispatch()
    local h_cap_fill = open_remote({
      text = "fill allowed", target = t_fill_only, dispatch = fd_cap_fill, target_mod = ft_cap_fill,
    })
    focus(h_cap_fill)
    support.wait(function() return #ft_cap_fill.preview_calls >= 1 end, 1000)
    complete_preview(ft_cap_fill.preview_calls[1])
    settle(30)
    keys("i<C-s>")
    support.wait(function() return #fd_cap_fill.requests == 1 end, 1000)
    support.eq(fd_cap_fill.requests[1].opts.action, "fill", "allowed fill action dispatched")
    fd_cap_fill.respond(1, { ok = true, status = "filled" })
    support.wait(function() return h_cap_fill.get_state() == "filled" end, 1000)

    -- ssh_tty metadata-only preview: border shows metadata marker (no ?:?.? or background),
    -- Ctrl-S fills only its target and Enter submits only its own target.
    local function make_tty_cand(id_suffix, tty, sid, loc_id)
      return {
        source = "ssh", host = "NucHost", host_label = "Nuc",
        location = { type = "ssh_tty", tty = tty, location_id = loc_id },
        tty = tty, short_id = tty:gsub("^/dev/", ""),
        session_id = sid, agent = "claude", generation = 3, version = 1,
        actions = { fill = true, submit = true },
        label = "Nuc · SSH · " .. tty:gsub("^/dev/", "") .. " · Claude · " .. sid:sub(1, 8),
        metadata_only = true,
      }
    end
    local tty_c1 = make_tty_cand("1", "/dev/pts/2", "aaaaaaaa-1111", "loc-tty-a")
    local tty_c2 = make_tty_cand("2", "/dev/pts/3", "bbbbbbbb-2222", "loc-tty-b")
    local ft_tty1 = make_fake_target({ tty_c1, tty_c2 })
    ft_tty1.preview_override = function(target)
      return {
        status = "ok", metadata_only = true, screen_preview = false,
        flashed = false, label = target.label, target = vim.deepcopy(target),
      }
    end
    local fd_tty1 = make_fake_dispatch()
    local h_tty1 = open_remote({ text = "tty-one-text", target = tty_c1, dispatch = fd_tty1, target_mod = ft_tty1 })
    focus(h_tty1)
    support.wait(function() return h_tty1.get_target_info() ~= nil end, 1500)
    settle(30)
    local top_tty1 = h_tty1.get_border_text().top
    support.truthy(top_tty1:find("%[元数据预览%]") ~= nil, "ssh_tty confirm border shows metadata preview marker")
    support.truthy(top_tty1:find("?:?.?", 1, true) == nil, "ssh_tty confirm border never shows ?:?.? placeholder")
    support.truthy(top_tty1:find("后台", 1, true) == nil, "ssh_tty metadata preview not labeled background")
    keys("i<C-s>")
    support.wait(function() return #fd_tty1.requests == 1 end, 1000)
    support.eq(fd_tty1.requests[1].opts.action, "fill", "ssh_tty Ctrl-S sends fill action")
    support.eq(fd_tty1.requests[1].opts.target.session_id, tty_c1.session_id, "ssh_tty Ctrl-S targets only tty1 session")
    close_if_alive(h_tty1)

    local ft_tty2 = make_fake_target({ tty_c1, tty_c2 })
    ft_tty2.preview_override = ft_tty1.preview_override
    local fd_tty2 = make_fake_dispatch()
    local h_tty2 = open_remote({ text = "tty-two-text", target = tty_c2, dispatch = fd_tty2, target_mod = ft_tty2 })
    focus(h_tty2)
    support.wait(function() return h_tty2.get_target_info() ~= nil end, 1500)
    settle(30)
    keys("<CR>")
    support.wait(function() return #fd_tty2.requests == 1 end, 1000)
    support.eq(fd_tty2.requests[1].opts.action, "submit", "ssh_tty Enter sends submit action")
    support.eq(fd_tty2.requests[1].opts.target.session_id, tty_c2.session_id, "ssh_tty Enter targets only tty2 session")
    close_if_alive(h_tty2)

    -- Scenario E4: pre-send revalidation failure blocks delivery and retains text;
    -- success allows the frozen target to proceed once.
    local ft_rv = make_fake_target({ t1, t2 })
    local rv_calls = {}
    ft_rv.revalidate = function(snapshot, opts, cb)
      table.insert(rv_calls, { snapshot = snapshot, opts = opts, cb = cb })
    end
    local fd_rv = make_fake_dispatch()
    local h_rv = open_remote({
      text = "revalidate me", target = t1, dispatch = fd_rv, target_mod = ft_rv,
    })
    focus(h_rv)
    support.wait(function() return #ft_rv.preview_calls >= 1 end, 1000)
    complete_preview(ft_rv.preview_calls[1])
    settle(30)
    keys("<CR>")
    support.wait(function() return #rv_calls == 1 end, 1000)
    support.eq(#fd_rv.requests, 0, "revalidation blocks dispatch until it returns")
    rv_calls[1].cb({ ok = false, status = "identity_stale", reason = "generation_changed" })
    support.wait(function() return h_rv.get_state() == "failed" end, 1000)
    support.eq(#fd_rv.requests, 0, "failed revalidation never dispatches")
    support.eq(h_rv.get_buf_text(), "revalidate me", "revalidation failure retains text")
    support.eq(h_rv.get_target().surface_id, t1.surface_id, "revalidation failure retains target")
    support.truthy(h_rv.get_border_text().top:find("失败", 1, true),
      "revalidation failure shown in border")
    support.truthy(tostring(h_rv.get_failure_reason()):find("目标已变化", 1, true) ~= nil,
      "revalidation failure reason retained")
    close_if_alive(h_rv)
    local ft_rv_ok = make_fake_target({ t1, t2 })
    local rv_ok_calls = {}
    ft_rv_ok.revalidate = function(snapshot, opts, cb)
      table.insert(rv_ok_calls, { snapshot = snapshot, opts = opts, cb = cb })
    end
    local fd_rv_ok = make_fake_dispatch()
    local h_rv_ok = open_remote({
      text = "revalidate ok", target = t1, dispatch = fd_rv_ok, target_mod = ft_rv_ok,
    })
    focus(h_rv_ok)
    support.wait(function() return #ft_rv_ok.preview_calls >= 1 end, 1000)
    complete_preview(ft_rv_ok.preview_calls[1])
    settle(30)
    keys("<CR>")
    support.wait(function() return #rv_ok_calls == 1 end, 1000)
    rv_ok_calls[1].cb({
      ok = true, status = "ok", reason = "ok", target = vim.deepcopy(t1),
      actions = { fill = true, submit = true }, generation = t1.generation,
    })
    support.wait(function() return #fd_rv_ok.requests == 1 end, 1000)
    support.eq(fd_rv_ok.requests[1].opts.action, "submit", "revalidated submit dispatched")
    fd_rv_ok.respond(1, { ok = true, status = "submitted" })
    support.wait(function() return h_rv_ok.get_state() == "submitted" end, 1000)

    -- Scenario A (AE1): transcribe in tab A, switch away during pending, return and
    -- temporarily switch target, polish, and submit only the polished final text.
    local target_mod = require("s2t.core.target")
    target_mod.reset()
    support.configure({
      output = { cmux = { enabled = true, cli = vim.fn.fnamemodify("tests/fixtures/cmux.lua", ":p"),
        dispatch_timeout_ms = 2000 } },
      audio = { save_audio_files = true },
    })

    local cand_claude = make_candidate("abab1111-0000-4000-8000-000000000021", "Claude Code", "claude")
    local cand_codex = make_candidate("cdcd2222-0000-4000-8000-000000000022", "Codex", "codex")
    cand_claude.version = nil
    cand_codex.version = nil
    cand_claude.workspace_id = "11111111-aaaa-4aaa-8aaa-000000000000"
    cand_codex.workspace_id = "11111111-aaaa-4aaa-8aaa-000000000000"

    -- Replace the cmux process with the offline executable fixture CLI and
    -- discovery with fixed sessions; the real target module and confirm UI run.
    local fixture_ws = "11111111-aaaa-4aaa-8aaa-000000000000"
    local fixture_self = "aaaa0001-0000-4000-8000-000000000000"
    local fixture_pane1 = "pane_20000000000040008000000000000001"
    local fixture_pane2 = "pane_20000000000040008000000000000002"
    local fixture_screen = "screen_10000000000040008000000000000001"
    local fixture_topology = {
      snapshot = {
        workspaces = {
          { id = fixture_ws, index = 0, name = "S2T Test", focused = false,
            extra = { key = fixture_ws } },
        },
        screens = {
          { id = fixture_screen, workspace_id = fixture_ws, index = 0, focused = false,
            layout = {
              active_pane_id = fixture_pane1,
              zoomed_pane_id = nil,
              root = {
                kind = "split",
                first = { kind = "leaf", pane_id = fixture_pane1,
                  tab_ids = { "tab_claude" }, active_tab_id = "tab_claude" },
                second = { kind = "leaf", pane_id = fixture_pane2,
                  tab_ids = { "tab_codex" }, active_tab_id = "tab_codex" },
              },
            } },
        },
        panes = {
          { id = fixture_pane1, screen_id = fixture_screen, focused = false, zoomed = false },
          { id = fixture_pane2, screen_id = fixture_screen, focused = false, zoomed = false },
        },
        tabs = {
          { id = "tab_claude", index = 0, pane_id = fixture_pane1,
            content_id = cand_claude.surface_id, content_kind = "terminal",
            name = "Claude Code", focused = true },
          { id = "tab_codex", index = 0, pane_id = fixture_pane2,
            content_id = cand_codex.surface_id, content_kind = "terminal",
            name = "Codex", focused = true },
        },
        terminals = {
          { id = cand_claude.surface_id, tab_id = "tab_claude", title = "Claude Code" },
          { id = cand_codex.surface_id, tab_id = "tab_codex", title = "Codex" },
        },
      },
      identify = {
        caller = {
          terminal_id = fixture_self,
          pane = fixture_pane1,
          screen = fixture_screen,
          tab = "tab_claude",
          workspace = fixture_ws,
        },
      },
      windows = {
        {
          id = "win-1", key_window = true, visible = true, workspace = fixture_ws,
          focused_pane = fixture_pane1, workspaces = { fixture_ws },
        },
      },
    }
    vim.env.S2T_CMUX_FIXTURE_TOPOLOGY = vim.json.encode(fixture_topology.snapshot)
    vim.env.S2T_CMUX_FIXTURE_IDENTIFY = vim.json.encode(fixture_topology.identify)
    vim.env.S2T_CMUX_FIXTURE_WINDOW_LIST = vim.json.encode(fixture_topology.windows)
    vim.env.S2T_CMUX_FIXTURE_SNAPSHOT_EXIT = ""
    vim.env.S2T_CMUX_FIXTURE_IDENTIFY_EXIT = ""
    vim.env.S2T_CMUX_FIXTURE_WINDOW_LIST_EXIT = ""
    vim.env.S2T_CMUX_FIXTURE_WORKSPACE_LIST_EXIT = ""
    vim.env.S2T_CMUX_FIXTURE_FLASH_RAN_FALSE = nil
    vim.env.S2T_CMUX_FIXTURE_FLASH_FAIL = nil
    vim.env.S2T_CMUX_FIXTURE_LOG = support.root .. "/scenario-a-cmux.log"
    vim.fn.delete(vim.env.S2T_CMUX_FIXTURE_LOG)

    local claude_adapter = require("s2t.output.claude")
    local codex_adapter = require("s2t.output.codex")
    local orig_claude_discover = claude_adapter.discover_sessions
    local orig_codex_discover = codex_adapter.discover_sessions
    claude_adapter.discover_sessions = function()
      return { ok = true, sessions = {
        { agent = "claude", surface_id = cand_claude.surface_id, session_id = "sess-abab1111",
          status = "idle", name = "one" },
      } }
    end
    codex_adapter.discover_sessions = function()
      return { ok = true, sessions = {
        { agent = "codex", surface_id = cand_codex.surface_id, session_id = "pid:22",
          status = "unknown" },
      } }
    end

    local fd_a = make_fake_dispatch()
    package.loaded["s2t.output.dispatch"] = fd_a

    local confirm_mod = require("s2t.ui.nui.confirm")
    local orig_confirm_open = confirm_mod.open
    local opened_confirms = {}
    confirm_mod.open = function(opts)
      local h = orig_confirm_open(opts)
      table.insert(opened_confirms, { handle = h, opts = opts })
      return h
    end
    local compare_mod = require("s2t.ui.nui.compare")
    local orig_compare_open = compare_mod.open
    local opened_compares = {}
    compare_mod.open = function(opts)
      local h = orig_compare_open(opts)
      table.insert(opened_compares, { handle = h, opts = opts })
      return h
    end

    local provider_mod = require("s2t.ai.provider")
    local saved_provider = {
      select_provider_interactive = provider_mod.select_provider_interactive,
      get_default_provider = provider_mod.get_default_provider,
      set_default_provider = provider_mod.set_default_provider,
      process_text = provider_mod.process_text,
    }
    local last_polish_opts, last_polish_text = nil, nil
    provider_mod.select_provider_interactive = function() return "deepseek" end
    provider_mod.get_default_provider = function() return "deepseek" end
    provider_mod.set_default_provider = function() end
    provider_mod.process_text = function(text, _, opts)
      last_polish_text = text
      last_polish_opts = opts
      return { cancel = function() end }
    end

    local doubao_mod = require("s2t.ai.doubao")
    local saved_doubao_transcribe = doubao_mod.transcribe_wav
    local last_doubao_opts = nil
    doubao_mod.transcribe_wav = function(_, opts)
      last_doubao_opts = opts
      return { cancel = function() end }
    end

    local orch = require("s2t.core.orchestrator")
    require("s2t.init").setup_autocmds()

    local tabA = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabnew")
    local tabB = vim.api.nvim_get_current_tabpage()
    vim.api.nvim_set_current_tabpage(tabA)
    vim.cmd("enew!")
    local origin_bufA = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(origin_bufA, 0, -1, false, { "origin A line" })
    vim.api.nvim_win_set_cursor(0, { 1, 0 })

    local orig_target_revalidate = target_mod.revalidate
    target_mod.revalidate = function(snapshot, _opts, cb)
      vim.schedule(function()
        cb({
          ok = true, status = "ok", reason = "ok", target = vim.deepcopy(snapshot),
          actions = snapshot.actions or { fill = true, submit = true },
          generation = snapshot.generation,
        })
      end)
    end
    local bind_default = assert(target_mod.bind(tabA, cand_claude))
    assert(target_mod.bind(tabB, cand_codex))
    local default_version = bind_default.version
    local default_surface = bind_default.surface_id

    local wav_path = support.root .. "/scenario-a.wav"
    support.write_file(wav_path, "RIFF-fake-audio")
    orch.transcribe_wav(wav_path)
    support.wait(function() return last_doubao_opts ~= nil end, 1000)
    -- Switch away while transcription is still running.
    vim.api.nvim_set_current_tabpage(tabB)
    settle(20)
    -- Transcription finishes on tab B: result must become pending for tab A.
    last_doubao_opts.on_final("后端接口返回文本", { duration = 1.5 })
    settle(30)
    support.eq(#opened_confirms, 0, "result pending while on other tab")
    support.eq(#fd_a.requests, 0, "no delivery while pending")
    -- Return to tab A: TabEnter shows the pending confirm with the snapshotted target.
    vim.api.nvim_set_current_tabpage(tabA)
    support.wait(function() return #opened_confirms == 1 end, 1500)
    local first_confirm = opened_confirms[1]
    support.eq(first_confirm.handle.get_state(), "pending", "pending confirm state")
    support.eq(first_confirm.opts.remote.target.surface_id, default_surface, "pending confirm uses binding target")
    focus(first_confirm.handle)
    support.wait(function()
      local info = first_confirm.handle.get_target_info()
      return info ~= nil and info.flashed == true
    end, 2500)
    support.truthy(first_confirm.handle.get_border_text().top:find(cand_claude.short_id, 1, true),
      "border shows default Claude target")
    -- Temporary Tab selection changes this request only.
    keys("<Tab>")
    support.wait(function() return first_confirm.handle.get_target().surface_id == cand_codex.surface_id end, 1000)
    support.truthy(first_confirm.handle.get_border_text().top:find(cand_codex.short_id, 1, true),
      "border shows temporarily selected Codex")
    support.eq(target_mod.get(tabA).surface_id, default_surface, "temporary Tab did not change default binding")
    support.eq(target_mod.get(tabA).version, default_version, "default binding version unchanged")
    -- Polish from the confirm window; result returns to the unified confirm entry.
    keys("p")
    support.wait(function() return last_polish_opts ~= nil end, 2000)
    support.eq(last_polish_text, "后端接口返回文本", "polish received current confirm text")
    support.eq(#fd_a.requests, 0, "polish stage did not dispatch")
    last_polish_opts.on_success({
      original_text = last_polish_text,
      output_text = "润色后的最终文本",
      model = "fake",
      usage = {},
    })
    support.wait(function() return #opened_compares == 1 end, 2000)
    support.truthy(opened_compares[1].opts.target_label:find(cand_codex.short_id, 1, true),
      "compare border retains Codex target")
    support.eq(opened_compares[1].opts.status_label, "待确认", "compare border shows pending status")
    focus(opened_compares[1].handle)
    settle(30)
    keys("<CR>")
    support.wait(function() return #opened_confirms == 2 end, 2000)
    local second_confirm = opened_confirms[2]
    support.eq(second_confirm.handle.get_state(), "pending", "polished confirm pending")
    support.eq(second_confirm.handle.get_target().surface_id, cand_codex.surface_id,
      "polished confirm retains temporary Codex target")
    support.eq(second_confirm.handle.get_buf_text(), "润色后的最终文本", "polished text shown")
    support.eq(#fd_a.requests, 0, "polish result did not auto-dispatch")
    focus(second_confirm.handle)
    settle(40)
    keys("<CR>")
    support.wait(function() return #fd_a.requests == 1 end, 1000)
    support.eq(fd_a.requests[1].opts.target.surface_id, cand_codex.surface_id,
      "final submit targets selected Codex")
    support.eq(fd_a.requests[1].opts.action, "submit", "final action submit")
    support.eq(fd_a.requests[1].opts.text, "润色后的最终文本", "only polished final text submitted")
    support.eq(fd_a.requests[1].opts.tabpage, tabA, "request owned by original tabpage")
    fd_a.respond(1, { ok = true, status = "submitted" })
    support.wait(function() return second_confirm.handle.get_state() == "submitted" end, 1000)
    support.wait(function() return not second_confirm.handle.is_alive() end, 1000)
    support.eq(target_mod.get(tabA).surface_id, default_surface, "default binding stays Claude after submit")
    support.eq(target_mod.get(tabA).version, default_version, "default binding version stays unchanged")
    support.eq(vim.api.nvim_buf_get_lines(origin_bufA, 0, -1, false)[1], "origin A line",
      "remote submit leaves origin buffer unchanged")
    local auth_id = first_confirm.opts.remote.target.auth_id
    support.truthy(auth_id ~= nil, "snapshot carried auth id")
    support.eq(target_mod.is_authorized(tabA, auth_id), false, "successful submit releases remote auth")

    -- Cleanup scenario A state and restore patched modules.
    claude_adapter.discover_sessions = orig_claude_discover
    codex_adapter.discover_sessions = orig_codex_discover
    confirm_mod.open = orig_confirm_open
    compare_mod.open = orig_compare_open
    provider_mod.select_provider_interactive = saved_provider.select_provider_interactive
    provider_mod.get_default_provider = saved_provider.get_default_provider
    provider_mod.set_default_provider = saved_provider.set_default_provider
    provider_mod.process_text = saved_provider.process_text
    doubao_mod.transcribe_wav = saved_doubao_transcribe
    package.loaded["s2t.output.dispatch"] = real_dispatch
    target_mod.revalidate = orig_target_revalidate
    target_mod.reset()
    if vim.api.nvim_tabpage_is_valid(tabB) then
      pcall(vim.api.nvim_set_current_tabpage, tabB)
      pcall(vim.cmd, "tabclose")
    end
    if vim.api.nvim_tabpage_is_valid(tabA) then
      pcall(vim.api.nvim_set_current_tabpage, tabA)
    end

    -- Scenario T1: tmux target shows host/location/client/state; detached background allowed,
    -- rejection keeps text editable, and f re-preview stays background-only.
    local tmux_loc = {
      type = "tmux", pane_id = "%3", tmux_session_id = "$1", window_id = "@2",
      pane_tty = "/dev/ttys003", socket = "/tmp/tmux-501/default",
      server_pid = 4242, server_start = "Mon Dec 19 10:00:00 2026",
    }
    local tmux_cand = {
      source = "tmux", host_label = "本机", location = vim.deepcopy(tmux_loc),
      pane_id = "%3", session_name = "work", window_name = "claude",
      agent = "claude", session_id = "sess-tmux-1", generation = 5,
      label = "本机 · work · claude · %3", visible = false, attached = false, version = 1,
    }
    local ft_t1 = make_fake_target({ tmux_cand })
    ft_t1.preview_override = function(t)
      return {
        status = "ok", visible = false, background = true, reason = "detached",
        flashed = false, label = t.label, target = vim.deepcopy(t),
      }
    end
    local fd_t1 = make_fake_dispatch()
    local h_t1 = open_remote({
      text = "background text", target = tmux_cand, target_mod = ft_t1, dispatch = fd_t1,
    })
    focus(h_t1)
    support.wait(function() return h_t1.get_target_info() ~= nil end, 1000)
    local top_t1 = h_t1.get_border_text().top
    support.truthy(top_t1:find("本机", 1, true) ~= nil, "tmux border shows host")
    support.truthy(top_t1:find("%3", 1, true) ~= nil, "tmux border shows terminal location")
    support.truthy(top_t1:find("claude", 1, true) ~= nil, "tmux border shows client")
    support.truthy(top_t1:find("待确认", 1, true) ~= nil, "tmux border shows state")
    support.truthy(top_t1:find("后台", 1, true) ~= nil, "tmux border marks background target")
    local before_f1 = #ft_t1.preview_calls
    keys("f")
    support.wait(function() return #ft_t1.preview_calls > before_f1 end, 1000)
    support.eq(ft_t1.preview_calls[#ft_t1.preview_calls].opts.flash, true,
      "background re-preview still requests provider hint (provider skips attach)")
    keys("<CR>")
    support.wait(function() return #fd_t1.requests == 1 end, 1000)
    support.eq(fd_t1.requests[1].opts.target.source, "tmux", "background tmux dispatch allowed")
    support.eq(fd_t1.requests[1].opts.target.location.pane_id, "%3", "tmux location forwarded")
    support.eq(fd_t1.requests[1].opts.action, "submit", "background Enter submits")
    fd_t1.respond(1, {
      ok = false, status = "failed", definite = true, code = "busy", message = "目标忙碌",
    })
    support.wait(function() return h_t1.get_state() == "failed" end, 1000)
    support.truthy(h_t1.is_alive(), "busy rejection keeps confirm open")
    support.eq(h_t1.get_buf_text(), "background text", "rejection retains body")
    support.eq(vim.api.nvim_get_option_value("modifiable", { buf = h_t1.bufnr }), true,
      "rejection leaves body editable")
    support.truthy(h_t1.get_border_text().top:find("失败", 1, true) ~= nil, "failure state shown")
    -- Edit after rejection and resubmit successfully.
    focus(h_t1)
    keys("A more<Esc>")
    settle(30)
    support.truthy(h_t1.get_buf_text():find("background text more", 1, true) ~= nil,
      "edited body kept after rejection")
    keys("<CR>")
    support.wait(function() return #fd_t1.requests == 2 end, 1000)
    fd_t1.respond(2, { ok = true, status = "submitted" })
    support.wait(function() return h_t1.get_state() == "submitted" end, 1000)
    support.wait(function() return not h_t1.is_alive() end, 1000)

    -- Scenario T2: temporary Tab switching distinguishes same pane id on different hosts;
    -- next request restores the default target.
    local ssh_cand = {
      source = "ssh", host = "HostB", host_label = "HostB", location = vim.deepcopy(tmux_loc),
      pane_id = "%3", session_name = "remote", window_name = "claude",
      agent = "claude", session_id = "sess-ssh-b", generation = 9,
      label = "HostB · remote · claude · %3", visible = false, attached = false, version = 1,
    }
    local ft_t2 = make_fake_target({ tmux_cand, ssh_cand })
    ft_t2.preview_override = function(t)
      return {
        status = "ok", visible = false, background = true, reason = "detached",
        flashed = false, label = t.label, target = vim.deepcopy(t),
      }
    end
    local fd_t2 = make_fake_dispatch()
    local h_t2 = open_remote({
      text = "temp switch", target = tmux_cand, target_mod = ft_t2, dispatch = fd_t2,
    })
    focus(h_t2)
    support.wait(function() return #ft_t2.preview_calls >= 1 end, 1000)
    keys("<Tab>")
    support.wait(function() return h_t2.get_target().source == "ssh" end, 1000)
    support.eq(h_t2.get_target().host, "HostB", "Tab switched to same-pane ssh target")
    support.truthy(h_t2.get_border_text().top:find("HostB", 1, true) ~= nil,
      "border shows temporary host")
    keys("<CR>")
    support.wait(function() return #fd_t2.requests == 1 end, 1000)
    support.eq(fd_t2.requests[1].opts.target.host, "HostB", "temporary target dispatched")
    support.eq(fd_t2.requests[1].opts.target.source, "ssh", "temporary source dispatched")
    fd_t2.respond(1, { ok = true, status = "submitted" })
    support.wait(function() return not h_t2.is_alive() end, 1000)
    local h_t2b = open_remote({
      text = "default restored", target = tmux_cand, target_mod = make_fake_target({ tmux_cand, ssh_cand }),
      dispatch = make_fake_dispatch(),
    })
    focus(h_t2b)
    support.truthy(h_t2b.get_border_text().top:find("HostB", 1, true) == nil,
      "next confirm restores default target, not temporary selection")
    close_if_alive(h_t2b)

    -- Scenario T3: Clear after an old popup was opened revokes authorization; old popup cannot send.
    support.configure({
      output = {
        cmux = { enabled = false, dispatch_timeout_ms = 300 },
        tmux = { enabled = true, local_enabled = true, hosts = {}, dispatch_timeout_ms = 300 },
      },
    })
    target_mod.reset()
    real_dispatch.reset()
    local tab_clear = vim.api.nvim_get_current_tabpage()
    assert(target_mod.bind(tab_clear, tmux_cand))
    local snap_clear = assert(target_mod.snapshot(tab_clear))
    target_mod.clear(tab_clear)
    support.eq(target_mod.get(tab_clear), nil, "Clear removed binding")
    support.eq(target_mod.is_authorized(tab_clear, snap_clear.auth_id), false,
      "Clear revoked unsubmitted authorization")
    local ft_t3 = make_fake_target({ tmux_cand })
    ft_t3.preview_override = function(t)
      return {
        status = "ok", visible = false, background = true, reason = "detached",
        flashed = false, label = t.label, target = vim.deepcopy(t),
      }
    end
    local clear_events = { results = {} }
    local h_t3 = require("s2t.ui.nui.confirm").open({
      text = "stale popup text",
      enter = true,
      deps = { target = ft_t3, dispatch = real_dispatch },
      remote = {
        target = snap_clear,
        tabpage = tab_clear,
        on_result = function(result) table.insert(clear_events.results, result) end,
      },
    })
    focus(h_t3)
    support.wait(function() return h_t3.get_target_info() ~= nil end, 1000)
    keys("<CR>")
    support.wait(function() return h_t3.get_state() == "failed" end, 1500)
    support.eq(real_dispatch.get_inflight(tmux_cand), nil, "no inflight request after clear")
    support.eq(h_t3.get_buf_text(), "stale popup text", "stale popup keeps body after clear rejection")
    support.eq(vim.api.nvim_get_option_value("modifiable", { buf = h_t3.bufnr }), true,
      "stale popup remains editable")
    support.truthy(#clear_events.results >= 1, "stale popup reported failed result")
    support.eq(clear_events.results[#clear_events.results].code, "authorization_revoked",
      "stale popup rejected with authorization_revoked")
    close_if_alive(h_t3)
    target_mod.reset()
    real_dispatch.reset()
    support.configure({
      output = {
        cmux = { enabled = false, dispatch_timeout_ms = 300 },
        tmux = { enabled = false, local_enabled = true, hosts = {}, dispatch_timeout_ms = 300 },
      },
    })
  end, debug.traceback)
  restore_notify()
  if not ok then
    error(err)
  end
end

main()
print("PASS confirm integration suite")
