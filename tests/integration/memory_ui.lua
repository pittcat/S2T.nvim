local support = dofile("tests/support.lua")
assert(support.ensure_nui(), "nui.nvim is required for memory UI integration tests")

local function settle(ms)
  vim.wait(ms or 30, function() return false end)
end

local function keys(seq)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(seq, true, false, true), "x", false)
end

local function close_floats()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and win ~= vim.api.nvim_get_current_win() then
      local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
      if ok and cfg.relative ~= "" then
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
  end
end

local function test_confirm_review()
  support.configure({ memory = { mode = "off", highlight = true } })
  local confirm = require("s2t.ui.nui.confirm")
  local text = "用 Neovim 打开 Claude Code，再用 Neovim 看 git hub。"
  local p1 = text:find("Neovim", 1, true)
  local p2 = text:find("Neovim", p1 + 6, true)
  local pc = text:find("Claude Code", 1, true)
  local refs = {
    { occurrence_id = "occ-1", rule_id = "r-1", revision = 2, from = "牛维姆", to = "Neovim",
      source_bytes = { 0, 9 }, display_bytes = { p1 - 1, p1 - 1 + 6 } },
    { occurrence_id = "occ-2", rule_id = "r-2", revision = 1, from = "cloud code", to = "Claude Code",
      source_bytes = { 0, 10 }, display_bytes = { pc - 1, pc - 1 + 11 } },
    { occurrence_id = "occ-3", rule_id = "r-3", revision = 3, from = "neo vim", to = "Neovim",
      source_bytes = { 0, 7 }, display_bytes = { p2 - 1, p2 - 1 + 6 } },
  }
  local restore_calls = {}
  local accept_calls = 0
  local gs = text:find("git hub", 1, true)
  local handle = confirm.open({
    text = text,
    enter = true,
    replacements = refs,
    suggestions = { { start = gs - 1, ["end"] = gs - 1 + 7, source = "git hub", target = "GitHub", support = "project" } },
    on_restore_once = function(hit, restore)
      table.insert(restore_calls, { id = hit.id, restore = restore })
      return true
    end,
    on_accept = function() accept_calls = accept_calls + 1 end,
  })
  local details = assert(handle:get_details())
  local ctrl = handle:get_controller()
  support.eq(#handle:get_hits(), 4, "three applied hits and one suggestion")
  support.eq(vim.api.nvim_get_current_win(), handle.winid, "focus stays on body when opened")
  support.truthy(details:is_open(), "details list expands by default")
  support.eq(details:get_selected().id, "applied:occ-1", "first item selected by text order")
  local lines = vim.api.nvim_buf_get_lines(details.bufnr, 0, -1, false)
  support.truthy(table.concat(lines, "\n"):find("已替换 3 处", 1, true) ~= nil, "applied header")
  support.truthy(table.concat(lines, "\n"):find("建议 1 条 · 未应用", 1, true) ~= nil, "suggestion header not applied")
  local hl_marks = vim.api.nvim_buf_get_extmarks(handle.bufnr, vim.api.nvim_get_namespaces()["s2t-memory"], 0, -1, {})
  support.truthy(#hl_marks >= 3, "inline ordinal markers on body")

  vim.api.nvim_win_set_cursor(handle.winid, { 1, pc - 1 })
  support.truthy(ctrl:enter_review(), "gm enters review")
  support.eq(vim.api.nvim_get_current_win(), details.winid, "review focuses list")
  support.eq(details:get_selected().source, "cloud code", "cursor hit preferred")
  keys("r")
  support.eq(details:get_selected().status, "restored", "r restores once")
  support.eq(handle.get_buf_text(), "用 Neovim 打开 cloud code，再用 Neovim 看 git hub。", "body text restored")
  keys("r")
  support.eq(details:get_selected().status, "active", "r again undoes restore")
  keys("<C-s>")
  support.eq(#restore_calls, 2, "restore callbacks")
  keys("<CR>")
  support.eq(vim.api.nvim_get_current_win(), handle.winid, "Enter returns to body")
  support.truthy(handle.is_alive(), "Enter in review does not send")
  settle(20)
  support.eq(accept_calls, 0, "no accept from review keys")

  -- Manual edit marks the hit edited and blocks old operations.
  local row, col = 0, pc - 1
  vim.api.nvim_buf_set_text(handle.bufnr, row, col, row, col + 11, { "Claude Xode" })
  settle(40)
  local edited = nil
  for _, hit in ipairs(handle:get_hits()) do
    if hit.source == "cloud code" then edited = hit end
  end
  support.eq(edited and edited.status, "edited", "slice mismatch marks edited")
  vim.cmd("undo")
  settle(40)
  local after_undo = nil
  for _, hit in ipairs(handle:get_hits()) do
    if hit.source == "cloud code" then after_undo = hit end
  end
  support.eq(after_undo and after_undo.status, "active", "native undo revalidates mark")
  support.eq(handle.get_buf_text(), text, "undo restores body text")

  handle.toggle_details()
  support.eq(details:is_open(), false, "gz collapses only this window list")
  handle.toggle_details()
  support.truthy(details:is_open(), "gz re-expands")
  handle.close()

  -- Empty result creates no list window.
  local empty = confirm.open({ text = "无命中文本", enter = true })
  local empty_details = empty:get_details()
  support.eq(empty_details:is_open(), false, "empty result releases list space")
  empty.close()
end

local function test_preview_flow()
  local preview_mod = require("s2t.ui.nui.memory_preview")
  local calls = { preview = {}, confirm = {} }
  local fake = {}
  function fake.memory(cfg, argv, cb)
    table.insert(calls.preview, vim.deepcopy(argv))
    if argv[1] == "review" then
      vim.schedule(function()
        cb(true, nil, { v = 1, ok = true, rules = {
          { id = "r-p", source = "cloud code", target = "Claude Code", state = "pending",
            revision = 2, match_mode = "exact" },
        } })
      end)
    elseif argv[1] == "preview" then
      local source, target, mode = argv[3], argv[5], argv[7]
      vim.schedule(function()
        cb(true, nil, { v = 1, ok = true, preview = {
          source = source, target = target, match_mode = mode, db_generation = "g-1",
          recommended_match_mode = "normalized",
          coverage_examples = { source }, not_covered_examples = { "Cloud Code" },
          simulated = false, sample_text = "sample",
          baseline = { text = "sample", applied = {}, diagnostics = {} },
          proposed = { text = "sample", applied = {}, diagnostics = {} },
          conflicts = {}, preview_required = mode ~= "exact",
          preview_token = "tok-" .. mode,
        } })
      end)
    end
    return { cancel = function() end }
  end
  function fake.confirm(cfg, payload, cb)
    table.insert(calls.confirm, vim.deepcopy(payload))
    vim.schedule(function()
      cb(true, nil, { v = 1, ok = true, rule = { id = "r-new", revision = 1 } })
    end)
    return { cancel = function() end }
  end
  local handle = preview_mod.open({
    client = fake,
    cfg = { timeout_ms = 50 },
    db_generation = "g-1",
    candidates = { { source = "cloud code", target = "Claude Code", reason = "term_like" } },
    sample_text = "please cloud code now",
  })
  support.truthy(handle and handle:is_alive(), "preview window opens immediately")
  support.truthy(handle:get_state().loading, "loading disables save")
  support.wait(function() return not handle:get_state().loading end, 1000)
  local loaded = handle:get_state()
  support.eq(loaded.command_mode, "exact", "new/existing mode inherited (exact)")
  support.eq(loaded.existing.id, "r-p", "existing pending rule found")
  support.eq(loaded.preview.preview_token, "tok-exact", "preview token loaded")
  local text = table.concat(handle:get_lines(), "\n")
  support.truthy(text:find("会替换", 1, true) ~= nil, "preview lists coverage")
  support.truthy(text:find("[精确]", 1, true) ~= nil, "preview marks selected mode")

  handle:cycle_mode()
  support.truthy(handle:get_state().loading, "mode switch reloads and disables save")
  support.eq(handle:get_state().preview, nil, "old token discarded on mode switch")
  local before = #calls.confirm
  handle:save()
  support.eq(#calls.confirm, before, "save blocked while preview loads")
  support.wait(function() return not handle:get_state().loading end, 1000)
  support.eq(handle:get_state().preview.preview_token, "tok-case_insensitive",
    "new mode preview token")
  handle:save()
  handle:save()
  support.eq(#calls.confirm, before + 1, "duplicate save writes once")
  support.wait(function() return not handle:is_alive() end, 1000)
  support.eq(calls.confirm[#calls.confirm].action, "approve", "existing pending uses confirm approve")
  support.eq(calls.confirm[#calls.confirm].expected_revision, 2, "expected revision passed")
  support.eq(calls.confirm[#calls.confirm].match_mode, "case_insensitive", "selected mode passed")
  support.eq(calls.confirm[#calls.confirm].preview_token, "tok-case_insensitive", "new token passed")
end

local function test_review_panel()
  local review_mod = require("s2t.ui.nui.memory_review")
  local calls = { memory = {}, command = {}, prompts = {} }
  local rules = {
    { id = "r-1", source = "neo vim", target = "Neovim", state = "pending", revision = 2,
      match_mode = "exact", conflicts = {} },
    { id = "r-2", source = "git hub", target = "GitHub", state = "pending", revision = 1,
      match_mode = "exact", conflicts = {} },
    { id = "r-3", source = "t max", target = "tmux", state = "paused", revision = 3,
      match_mode = "exact", conflicts = {
        { rule_id = "r-9", source = "t max", target = "Tmax", state = "active", revision = 1,
          match_mode = "exact" },
      } },
  }
  local batch_fail = true
  local fake = {}
  function fake.memory(cfg, argv, payload, cb)
    if type(payload) == "function" then
      cb = payload
      payload = nil
    end
    table.insert(calls.memory, { argv = vim.deepcopy(argv), payload = vim.deepcopy(payload) })
    local action = argv[1]
    vim.schedule(function()
      if action == "review" then
        cb(true, nil, { v = 1, ok = true, rules = vim.deepcopy(rules) })
      elseif action == "approve-batch" then
        if batch_fail then
          batch_fail = false
          cb(false, { code = "revision_mismatch" })
        else
          cb(true, nil, { v = 1, ok = true, approved = { { id = "r-1" }, { id = "r-2" } } })
        end
      elseif action == "approve" then
        cb(true, nil, { v = 1, ok = true, rule = { id = argv[2], state = "active", revision = 5 } })
      elseif action == "reject" or action == "disable" then
        cb(true, nil, { v = 1, ok = true })
      else
        cb(true, nil, { v = 1, ok = true, rules = vim.deepcopy(rules) })
      end
    end)
    return { cancel = function() end }
  end
  function fake.command(cfg, argv, cb)
    table.insert(calls.command, vim.deepcopy(argv))
    vim.schedule(function()
      if argv[1] == "observations" then
        cb(true, nil, { v = 1, ok = true, observations = {
          { source = "short", target = "Short", category = "term_like", votes = 1,
            occurrences = 1, days = 1, state = "ready" },
        } })
      elseif argv[1] == "stats" then
        cb(true, nil, { v = 1, ok = true, policy = { mode = "shadow", version = "dynamic-v2" },
          window = { days = 30 }, recordings = 2,
          observations = { votes = 2, occurrences = 3, pairs = 1 },
          feedback = { kept = 1, reverted = 0, competing = 0, unknown = 0 },
          rules = { pending = 2, active = 1, paused = 1, rejected = 0, disabled = 0 } })
      elseif argv[1] == "explain" then
        cb(true, nil, { v = 1, ok = true, source = argv[3], status = "pending",
          reasons = { "pending_review" },
          pairs = { { target = "Neovim", category = "term_like", votes = 2, occurrences = 3,
            days = 1, rule = { id = "r-1", state = "pending", revision = 2 } } },
          rules = { { id = "r-1", state = "pending", revision = 2 } }, competing_targets = {} })
      end
    end)
    return { cancel = function() end }
  end
  local saved_select = vim.ui.select
  vim.ui.select = function(items, opts, cb)
    table.insert(calls.prompts, opts.prompt)
    cb(items[2])
  end
  local panel = review_mod.open({ cfg = {}, client = fake, project_id = "prj-test" })
  support.wait(function() return not panel:get_state().loading end, 1000)
  local state = panel:get_state()
  support.eq(#state.items, 2, "pending tab lists pending items only")
  support.eq(state.items[1].selectable, true, "low-risk pending selectable")
  panel:select_id("r-1")
  panel:toggle_select()
  panel:select_id("r-2")
  panel:toggle_select()
  panel:approve_action()
  support.wait(function() return #calls.memory >= 3 end, 1000)
  support.eq(panel:get_state().selected_ids["r-1"], true, "selection retained by ID after batch error")
  support.eq(panel:get_state().selected_ids["r-2"], true, "second selection retained by ID")
  panel:approve_action()
  support.wait(function() return #calls.memory >= 4 end, 1000)
  local batch_calls = {}
  for _, item in ipairs(calls.memory) do
    if item.argv[1] == "approve-batch" then
      batch_calls[#batch_calls + 1] = item
    end
  end
  support.eq(#batch_calls, 2, "batch approve retried once after refresh")
  support.eq(batch_calls[1].payload.items[1].expected_revision, 2, "expected revision sent")

  panel:load_tab(4)
  support.wait(function() return not panel:get_state().loading end, 1000)
  local conflict_state = panel:get_state()
  support.eq(#conflict_state.items, 1, "conflict tab lists paused/conflicting rule")
  support.eq(conflict_state.items[1].selectable, false, "conflict rule excluded from batch")
  panel:select_id("r-3")
  panel:toggle_select()
  support.eq(panel:get_state().selected_ids["r-3"], nil, "toggle refuses conflict selection")
  panel:approve_action()
  support.wait(function()
    for _, c in ipairs(calls.memory) do
      if c.argv[1] == "approve" then return true end
    end
    return false
  end, 1000)
  local approved_conflict = nil
  for _, c in ipairs(calls.memory) do
    if c.argv[1] == "approve" then approved_conflict = c end
  end
  support.truthy(approved_conflict and vim.tbl_contains(approved_conflict.argv, "--confirm-conflict"),
    "conflict approve requires explicit confirm flag")

  panel:load_tab(3)
  support.wait(function() return not panel:get_state().loading end, 1000)
  support.eq(panel:get_state().items[1].kind, "observation", "learning tab shows observations")
  panel:load_tab(5)
  support.wait(function() return not panel:get_state().loading end, 1000)
  support.truthy(table.concat(panel:get_lines(), "\n"):find("策略: mode=shadow", 1, true) ~= nil,
    "stats tab renders policy")
  panel:load_tab(1)
  support.wait(function() return not panel:get_state().loading end, 1000)
  panel:select_id("r-1")
  panel:activate_current()
  support.wait(function() return #panel:get_state().detail_lines > 0 end, 1000)
  support.truthy(table.concat(panel:get_state().detail_lines, "\n"):find("pending_review", 1, true) ~= nil,
    "Enter shows explain evidence")
  panel:reject_current()
  support.wait(function()
    for _, c in ipairs(calls.memory) do
      if c.argv[1] == "reject" then return true end
    end
    return false
  end, 1000)
  vim.ui.select = saved_select
  panel:close()
end

local ok, err = xpcall(function()
  close_floats()
  test_confirm_review()
  close_floats()
  test_preview_flow()
  close_floats()
  test_review_panel()
  close_floats()
end, debug.traceback)
support.configure({ memory = { mode = "off" } })
if not ok then
  error(err)
end
print("PASS memory UI integration suite")
