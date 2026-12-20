local support = dofile("tests/support.lua")
assert(support.ensure_nui(), "nui.nvim is required for memory integration tests")

local function settle(ms)
  vim.wait(ms or 30, function()
    return false
  end)
end

local function keys(seq)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(seq, true, false, true), "x", false)
end

local function focus(handle)
  if handle and handle.winid and vim.api.nvim_win_is_valid(handle.winid) then
    vim.api.nvim_set_current_win(handle.winid)
  end
end

local function buf_text(bufnr)
  return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
end

local function make_origin()
  vim.cmd("enew!")
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  return buf
end

local function close_if_alive(handle)
  if handle and handle.is_alive and handle.is_alive() then
    pcall(handle.close)
  end
end

local function main_fake()
  local real_client = require("s2t.memory.client")
  local original_client_loaded = package.loaded["s2t.memory.client"]

  local fake = {
    correct_calls = {},
    learn_calls = {},
    memory_calls = {},
    init_calls = {},
    correct_cancelled = 0,
    correct_handler = nil,
  }
  function fake.reset()
    fake.correct_calls = {}
    fake.learn_calls = {}
    fake.memory_calls = {}
    fake.correct_cancelled = 0
    fake.correct_handler = nil
  end
  function fake.init(cfg, cb)
    table.insert(fake.init_calls, vim.deepcopy(cfg))
    if cb then
      cb(true, nil, {
        v = 1,
        ok = true,
        protocol_version = 1,
        schema_version = 1,
        db_generation = "g-test",
      })
    end
    return { cancel = function() end }
  end
  function fake.correct(cfg, payload, cb)
    table.insert(fake.correct_calls, {
      cfg = vim.deepcopy(cfg),
      payload = vim.deepcopy(payload),
    })
    local handle = {}
    handle.cancel = function()
      fake.correct_cancelled = fake.correct_cancelled + 1
    end
    if fake.correct_handler then
      fake.correct_handler(payload, cb, handle)
    else
      vim.schedule(function()
        cb(true, nil, {
          v = 1,
          text = payload.text,
          applied = {},
          db_generation = "g-test",
          not_ready = false,
        })
      end)
    end
    return handle
  end
  function fake.learn(cfg, payload, cb)
    table.insert(fake.learn_calls, {
      cfg = vim.deepcopy(cfg),
      payload = vim.deepcopy(payload),
    })
    if cb then
      vim.schedule(function()
        cb(true, nil, {
          v = 1,
          duplicate = false,
          stale_generation = false,
          stale_event = false,
          candidates = 0,
          paused = 0,
          skipped = {},
        })
      end)
    end
    return { cancel = function() end }
  end
  function fake.memory(cfg, argv, cb)
    table.insert(fake.memory_calls, {
      cfg = vim.deepcopy(cfg),
      argv = vim.deepcopy(argv),
    })
    if cb then
      cb(true, nil, {
        v = 1,
        ok = true,
        rules = {
          { id = "r-demo", state = "pending", revision = 1, source = "牛维姆", target = "Neovim" },
        },
      })
    end
    return { cancel = function() end }
  end
  package.loaded["s2t.memory.client"] = fake

  support.configure({
    memory = {
      mode = "off",
      data_dir = support.root .. "/memory-fake",
      timeout_ms = 800,
      learn_timeout_ms = 800,
    },
    output = { cmux = { enabled = false, dispatch_timeout_ms = 300 } },
  })
  local orch = require("s2t.core.orchestrator")
  require("s2t.commands").register()
  require("s2t.init").setup_autocmds()

  local doubao = require("s2t.ai.doubao")
  local saved_doubao = doubao.transcribe_wav
  local last_doubao_opts = nil
  doubao.transcribe_wav = function(_, opts)
    last_doubao_opts = opts
    return { cancel = function() end }
  end

  local confirm_mod = require("s2t.ui.nui.confirm")
  local original_confirm_open = confirm_mod.open
  local opened = {}
  confirm_mod.open = function(opts)
    local handle = original_confirm_open(opts)
    table.insert(opened, { handle = handle, opts = opts })
    return handle
  end

  local compare_mod = require("s2t.ui.nui.compare")
  local original_compare_open = compare_mod.open
  local compares = {}
  compare_mod.open = function(opts)
    local handle = original_compare_open(opts)
    table.insert(compares, { handle = handle, opts = opts })
    return handle
  end

  local wav_path = support.root .. "/memory-fixed.wav"
  support.write_file(wav_path, "RIFF-fake-memory-audio")

  local function start_transcribe(text)
    local origin = make_origin()
    local base_opened = #opened
    last_doubao_opts = nil
    orch.transcribe_wav(wav_path)
    support.wait(function()
      return last_doubao_opts ~= nil
    end, 1000)
    last_doubao_opts.on_final(text, { duration = 0.5 })
    return origin, base_opened
  end

  local ok, err = xpcall(function()
    -- Scenario 1: observe mode never changes displayed text, still learns user edits,
    -- and the management command uses the configured client.
    support.configure({
      memory = {
        mode = "observe",
        data_dir = support.root .. "/memory-observe",
        timeout_ms = 800,
      },
    })
    fake.reset()
    local held = nil
    fake.correct_handler = function(payload, cb, handle)
      held = { payload = payload, cb = cb, handle = handle }
    end
    local origin1, base_open1 = start_transcribe("用牛维姆打开")
    support.wait(function()
      return held ~= nil
    end, 1000)
    support.eq(#opened, base_open1, "confirm waits for correct before opening")
    support.eq(fake.correct_calls[1].payload.observe, true, "observe sends observe=true")
    support.eq(fake.correct_calls[1].cfg.data_dir, support.root .. "/memory-observe",
      "configured data dir passed to client")
    held.cb(true, nil, {
      v = 1,
      text = "用牛维姆打开",
      applied = {},
      db_generation = "g-observe",
      not_ready = false,
    })
    support.wait(function()
      return #opened == base_open1 + 1
    end, 1500)
    local confirm1 = opened[#opened]
    support.eq(confirm1.handle.get_buf_text(), "用牛维姆打开", "observe displays original text")
    support.eq(confirm1.opts.text, "用牛维姆打开", "observe passes original text")
    focus(confirm1.handle)
    vim.api.nvim_buf_set_lines(confirm1.handle.bufnr, 0, -1, false, { "用Neovim打开" })
    keys("<CR>")
    support.wait(function()
      return #fake.learn_calls == 1
    end, 1500)
    support.wait(function()
      return buf_text(origin1):find("用Neovim打开", 1, true) ~= nil
    end, 1000)
    local learn1 = fake.learn_calls[1].payload
    support.eq(learn1.v, 1, "learn protocol version")
    support.eq(learn1.db_generation, "g-observe", "learn generation")
    support.truthy(type(learn1.utterance_id) == "string" and learn1.utterance_id ~= "", "utterance id")
    support.truthy(type(learn1.event_id) == "string" and learn1.event_id ~= "", "event id")
    support.truthy(learn1.created_at:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$") ~= nil,
      "recording timestamp is RFC3339 UTC")
    support.eq(#learn1.segments, 1, "single asr stage")
    support.eq(learn1.segments[1].stage, "asr", "stage name")
    support.eq(learn1.segments[1].before, "用牛维姆打开", "actual displayed before")
    support.eq(learn1.segments[1].after, "用Neovim打开", "edited after")
    support.eq(#learn1.segments[1].applied, 0, "observe has no applied refs")

    fake.memory_calls = {}
    vim.cmd("S2TMemory review")
    support.wait(function()
      return #fake.memory_calls == 1
    end, 1000)
    support.eq(fake.memory_calls[1].argv, { "review" }, "S2TMemory review argv")
    vim.cmd([[S2TMemory add --source "Claude 扣" --target "Claude Code" --state pending]])
    support.wait(function()
      return #fake.memory_calls == 2
    end, 1000)
    support.eq(fake.memory_calls[2].argv,
      { "add", "--source", "Claude 扣", "--target", "Claude Code", "--state", "pending" },
      "S2TMemory quoted args preserved")

    -- Scenario 2: active mode applies approved rules, highlights ranges, captures the
    -- real displayed text and keeps applied refs in the learn payload.
    support.configure({
      memory = {
        mode = "active",
        data_dir = support.root .. "/memory-active",
        timeout_ms = 800,
        highlight = true,
      },
    })
    fake.reset()
    local applied_ref = {
      occurrence_id = "occ-1",
      rule_id = "r-1",
      revision = 2,
      from = "牛维姆",
      to = "Neovim",
      source_bytes = { 3, 12 },
      display_bytes = { 3, 9 },
    }
    fake.correct_handler = function(payload, cb)
      vim.schedule(function()
        cb(true, nil, {
          v = 1,
          text = "用Neovim打开",
          applied = { applied_ref },
          db_generation = "g-active",
          not_ready = false,
        })
      end)
    end
    local origin2, base_open2 = start_transcribe("用牛维姆打开")
    support.wait(function()
      return #opened == base_open2 + 1
    end, 1500)
    local confirm2 = opened[#opened]
    support.eq(fake.correct_calls[1].payload.observe, false, "active sends observe=false")
    support.eq(confirm2.handle.get_buf_text(), "用Neovim打开", "active applies corrected display")
    local ns = vim.api.nvim_get_namespaces()["s2t-memory"]
    support.truthy(ns ~= nil, "memory highlight namespace exists")
    local marks = vim.api.nvim_buf_get_extmarks(confirm2.handle.bufnr, ns, 0, -1, { details = true })
    support.truthy(#marks >= 1, "active correction has highlight/original marker")
    focus(confirm2.handle)
    vim.api.nvim_buf_set_lines(confirm2.handle.bufnr, 0, -1, false, { "用Neovim打开!" })
    keys("<CR>")
    support.wait(function()
      return #fake.learn_calls == 1
    end, 1500)
    support.wait(function()
      return buf_text(origin2):find("用Neovim打开!", 1, true) ~= nil
    end, 1000)
    local learn2 = fake.learn_calls[1].payload
    support.eq(learn2.db_generation, "g-active", "active generation")
    support.eq(learn2.segments[1].before, "用Neovim打开", "active confirm before is actual display")
    support.eq(learn2.segments[1].after, "用Neovim打开!", "active after edited text")
    support.eq(#learn2.segments[1].applied, 1, "active applied ref kept")
    support.eq(learn2.segments[1].applied[1].rule_id, "r-1", "applied rule id")
    support.eq(learn2.segments[1].applied[1].revision, 2, "applied revision")
    support.eq(learn2.segments[1].applied[1].display_bytes, { 3, 9 }, "display bytes kept")

    -- Scenario 3: timeout/CLI failure and not_ready fall back to original text,
    -- open exactly once, and never submit learn.
    fake.reset()
    fake.correct_handler = function(_, cb)
      vim.schedule(function()
        cb(false, { code = "timeout" }, nil)
      end)
    end
    local origin3, base_open3 = start_transcribe("用牛维姆打开")
    support.wait(function()
      return #opened == base_open3 + 1
    end, 1500)
    local confirm3 = opened[#opened]
    support.eq(confirm3.handle.get_buf_text(), "用牛维姆打开", "timeout falls back to original")
    support.eq(#opened, base_open3 + 1, "timeout opens confirm exactly once")
    focus(confirm3.handle)
    keys("<CR>")
    support.wait(function()
      return buf_text(origin3):find("用牛维姆打开", 1, true) ~= nil
    end, 1000)
    settle(30)
    support.eq(#fake.learn_calls, 0, "timeout fallback does not learn")

    fake.reset()
    fake.correct_handler = function(payload, cb)
      vim.schedule(function()
        cb(true, nil, {
          v = 1,
          text = payload.text,
          applied = {},
          db_generation = vim.NIL,
          not_ready = true,
        })
      end)
    end
    local origin3b, base_open3b = start_transcribe("用牛维姆打开")
    support.wait(function()
      return #opened == base_open3b + 1
    end, 1500)
    local confirm3b = opened[#opened]
    support.eq(confirm3b.handle.get_buf_text(), "用牛维姆打开", "not_ready falls back to original")
    focus(confirm3b.handle)
    keys("<CR>")
    support.wait(function()
      return buf_text(origin3b):find("用牛维姆打开", 1, true) ~= nil
    end, 1000)
    settle(30)
    support.eq(#fake.learn_calls, 0, "not_ready does not learn")

    -- Scenario 4: cancel while correct is pending discards the session and ignores
    -- a late callback; confirm is never opened.
    fake.reset()
    local pending_held = nil
    fake.correct_handler = function(payload, cb, handle)
      pending_held = { payload = payload, cb = cb, handle = handle }
    end
    local _, base_open4 = start_transcribe("用牛维姆打开")
    support.wait(function()
      return pending_held ~= nil
    end, 1000)
    local before_cancel = fake.correct_cancelled
    orch.cancel()
    support.wait(function()
      return fake.correct_cancelled == before_cancel + 1
    end, 1000)
    settle(30)
    support.eq(#opened, base_open4, "cancel before correct keeps confirm closed")
    pending_held.cb(true, nil, {
      v = 1,
      text = "用Neovim打开",
      applied = { applied_ref },
      db_generation = "g-late",
      not_ready = false,
    })
    settle(40)
    support.eq(#opened, base_open4, "late correct callback is ignored after cancel")
    support.eq(#fake.learn_calls, 0, "cancel never learns")

    -- Scenario 4b: cross-tab pending keeps the recording-scoped memory context,
    -- displays corrected text when the tab is shown, and learns only after accept.
    support.configure({
      memory = {
        mode = "active",
        data_dir = support.root .. "/memory-tabs",
        timeout_ms = 800,
        highlight = false,
      },
    })
    fake.reset()
    local tab_held = nil
    fake.correct_handler = function(payload, cb, handle)
      tab_held = { payload = payload, cb = cb, handle = handle }
    end
    local tab_a = vim.api.nvim_get_current_tabpage()
    local origin_tab_a = make_origin()
    local base_open_tab = #opened
    last_doubao_opts = nil
    orch.transcribe_wav(wav_path)
    support.wait(function()
      return last_doubao_opts ~= nil
    end, 1000)
    vim.cmd("tabnew")
    local tab_b = vim.api.nvim_get_current_tabpage()
    last_doubao_opts.on_final("用牛维姆打开", { duration = 0.5 })
    support.wait(function()
      return tab_held ~= nil
    end, 1000)
    tab_held.cb(true, nil, {
      v = 1,
      text = "用Neovim打开",
      applied = { applied_ref },
      db_generation = "g-tabs",
      not_ready = false,
    })
    settle(50)
    support.eq(#opened, base_open_tab, "cross-tab result waits instead of opening in other tab")
    vim.api.nvim_set_current_tabpage(tab_a)
    support.wait(function()
      return #opened == base_open_tab + 1
    end, 1500)
    local tab_confirm = opened[#opened]
    support.eq(tab_confirm.handle.get_buf_text(), "用Neovim打开",
      "cross-tab pending uses corrected memory display")
    focus(tab_confirm.handle)
    vim.api.nvim_buf_set_lines(tab_confirm.handle.bufnr, 0, -1, false, { "用Neovim打开!" })
    keys("<CR>")
    support.wait(function()
      return #fake.learn_calls == 1
    end, 1500)
    support.wait(function()
      return buf_text(origin_tab_a):find("用Neovim打开!", 1, true) ~= nil
    end, 1000)
    local tab_payload = fake.learn_calls[1].payload
    support.eq(tab_payload.db_generation, "g-tabs", "cross-tab generation")
    support.eq(tab_payload.segments[1].before, "用Neovim打开", "cross-tab before")
    support.eq(tab_payload.segments[1].after, "用Neovim打开!", "cross-tab after")
    support.eq(#tab_payload.segments[1].applied, 1, "cross-tab applied kept")
    if vim.api.nvim_tabpage_is_valid(tab_b) then
      pcall(vim.api.nvim_set_current_tabpage, tab_b)
      pcall(vim.cmd, "tabclose")
    end
    if vim.api.nvim_tabpage_is_valid(tab_a) then
      pcall(vim.api.nvim_set_current_tabpage, tab_a)
    end

    -- Remote setup helpers.
    local target_mod = require("s2t.core.target")
    local saved_target = {
      snapshot = target_mod.snapshot,
      revalidate = target_mod.revalidate,
      preview = target_mod.preview,
      list_candidates = target_mod.list_candidates,
      release_auth = target_mod.release_auth,
    }
    local saved_dispatch = package.loaded["s2t.output.dispatch"]
    local remote_target = {
      surface_id = "surface-memory-1",
      workspace_id = "workspace-memory-1",
      label = "S2T Test · Claude Code · mem1",
      visible = true,
      version = 1,
      target_version = 1,
      actions = { fill = true, submit = true },
      agent = "claude",
      session_id = "sess-mem1",
      session_name = "one",
      window_name = "win",
      pane_id = "%1",
    }
    target_mod.snapshot = function()
      return vim.deepcopy(remote_target)
    end
    target_mod.revalidate = function(snapshot, _opts, cb)
      vim.schedule(function()
        cb({
          ok = true,
          status = "ok",
          reason = "ok",
          target = vim.deepcopy(snapshot),
          actions = { fill = true, submit = true },
          generation = snapshot.generation,
        })
      end)
    end
    target_mod.preview = function(target, _opts, cb)
      vim.schedule(function()
        cb({
          status = "ok",
          visible = true,
          flashed = true,
          label = target.label,
          target = vim.deepcopy(target),
        })
      end)
    end
    target_mod.list_candidates = function(_, cb)
      vim.schedule(function()
        cb({ ok = true, candidates = { vim.deepcopy(remote_target) } })
      end)
    end
    target_mod.release_auth = function() end
    local fd = {
      requests = {},
      revoked = {},
      validate_text = function()
        return true
      end,
    }
    function fd.request(opts, cb)
      local id = "req-" .. tostring(#fd.requests + 1)
      local item = { id = id, opts = vim.deepcopy(opts), cb = cb }
      table.insert(fd.requests, item)
      return { request_id = id, state = "sending" }
    end
    function fd.respond(index, result)
      local item = assert(fd.requests[index], "missing fake dispatch request " .. tostring(index))
      local payload = vim.tbl_extend("force", {
        request_id = item.id,
        target_version = item.opts.target.version or item.opts.target.target_version or 1,
        action = item.opts.action,
        definite = true,
        elapsed_ms = 1,
      }, result)
      item.cb(payload)
    end
    function fd.revoke_tab(tabpage)
      table.insert(fd.revoked, tabpage)
    end
    function fd.reset() end
    package.loaded["s2t.output.dispatch"] = fd

    -- Scenario 5: remote accepted/unknown with ok=true never learn; edited retry
    -- submitted learns once; duplicate success callbacks do not double-submit.
    support.configure({
      memory = {
        mode = "active",
        data_dir = support.root .. "/memory-remote",
        timeout_ms = 800,
        highlight = false,
      },
    })
    fake.reset()
    fd.requests = {}
    fake.correct_handler = function(_, cb)
      vim.schedule(function()
        cb(true, nil, {
          v = 1,
          text = "用Neovim打开",
          applied = { applied_ref },
          db_generation = "g-remote",
          not_ready = false,
        })
      end)
    end
    local origin5, base_open5 = start_transcribe("用牛维姆打开")
    support.wait(function()
      return #opened == base_open5 + 1
    end, 1500)
    local remote1 = opened[#opened]
    support.truthy(remote1.opts.remote ~= nil, "remote confirm opened")
    focus(remote1.handle)
    settle(40)
    keys("<CR>")
    support.wait(function()
      return #fd.requests == 1
    end, 1500)
    support.eq(fd.requests[1].opts.action, "submit", "remote Enter submits")
    fd.respond(1, { ok = true, status = "accepted", code = "accepted" })
    support.wait(function()
      return remote1.handle.get_state() == "accepted"
    end, 1000)
    settle(30)
    support.eq(#fake.learn_calls, 0, "accepted with ok=true never learns")
    vim.api.nvim_buf_set_lines(remote1.handle.bufnr, 0, -1, false, { "用Neovim打开!" })
    vim.api.nvim_exec_autocmds("TextChangedI", { buffer = remote1.handle.bufnr })
    support.wait(function()
      return remote1.handle.get_state() == "pending"
    end, 1000)
    keys("<CR>")
    support.wait(function()
      return #fd.requests == 2
    end, 1500)
    fd.respond(2, { ok = true, status = "submitted" })
    support.wait(function()
      return #fake.learn_calls == 1
    end, 1500)
    support.wait(function()
      return not remote1.handle.is_alive()
    end, 1000)
    local remote_payload = fake.learn_calls[1].payload
    support.eq(remote_payload.db_generation, "g-remote", "remote generation")
    support.eq(remote_payload.segments[1].before, "用Neovim打开", "remote before display")
    support.eq(remote_payload.segments[1].after, "用Neovim打开!", "remote retry final text")
    support.eq(#remote_payload.segments[1].applied, 1, "remote applied kept")
    fd.respond(2, { ok = true, status = "submitted" })
    settle(30)
    support.eq(#fake.learn_calls, 1, "duplicate success callback does not double-submit")
    support.truthy(buf_text(origin5):find("用Neovim打开", 1, true) == nil, "remote does not paste origin")

    -- Remote unknown with ok=true also never learns; cancelling discards.
    fake.reset()
    fd.requests = {}
    local _, base_open5b = start_transcribe("用牛维姆打开")
    support.wait(function()
      return #opened == base_open5b + 1
    end, 1500)
    local remote_unknown = opened[#opened]
    focus(remote_unknown.handle)
    settle(40)
    keys("<CR>")
    support.wait(function()
      return #fd.requests == 1
    end, 1500)
    fd.respond(1, { ok = true, status = "unknown", code = "unknown" })
    support.wait(function()
      return remote_unknown.handle.get_state() == "unknown"
    end, 1000)
    settle(30)
    support.eq(#fake.learn_calls, 0, "unknown with ok=true never learns")
    keys("q")
    support.wait(function()
      return not remote_unknown.handle.is_alive()
    end, 1000)
    settle(30)
    support.eq(#fake.learn_calls, 0, "remote cancel never learns")

    -- Scenario 6: remote polish reopens confirm with model result as the next before;
    -- learn has asr human edit plus unchanged polish stage, no model rewrite candidate.
    local provider = require("s2t.ai.provider")
    local saved_provider = {
      select_provider_interactive = provider.select_provider_interactive,
      get_default_provider = provider.get_default_provider,
      set_default_provider = provider.set_default_provider,
      process_text = provider.process_text,
    }
    provider.select_provider_interactive = function()
      return "deepseek"
    end
    provider.get_default_provider = function()
      return "deepseek"
    end
    provider.set_default_provider = function() end
    local polish_opts, polish_text = nil, nil
    provider.process_text = function(text, _, opts)
      polish_text = text
      polish_opts = opts
      return { cancel = function() end }
    end
    fake.reset()
    fd.requests = {}
    fake.correct_handler = function(_, cb)
      vim.schedule(function()
        cb(true, nil, {
          v = 1,
          text = "用Neovim打开",
          applied = { applied_ref },
          db_generation = "g-remote",
          not_ready = false,
        })
      end)
    end
    local _, base_open6 = start_transcribe("用牛维姆打开")
    support.wait(function()
      return #opened == base_open6 + 1
    end, 1500)
    local remote_polish = opened[#opened]
    focus(remote_polish.handle)
    settle(40)
    vim.api.nvim_buf_set_lines(remote_polish.handle.bufnr, 0, -1, false, { "请用Neovim打开" })
    local compares_before = #compares
    keys("p")
    support.wait(function()
      return polish_opts ~= nil
    end, 1500)
    support.eq(polish_text, "请用Neovim打开", "polish receives current confirm edit")
    support.eq(#fd.requests, 0, "polish stage does not dispatch")
    polish_opts.on_success({
      original_text = polish_text,
      output_text = "请使用Neovim打开",
      model = "fake",
      usage = {},
    })
    support.wait(function()
      return #compares == compares_before + 1
    end, 1500)
    local compare_handle = compares[#compares].handle
    focus(compare_handle)
    settle(30)
    keys("<CR>")
    support.wait(function()
      return #opened == base_open6 + 2
    end, 1500)
    local polished_confirm = opened[#opened]
    support.eq(polished_confirm.handle.get_buf_text(), "请使用Neovim打开",
      "polished result reopens in confirm")
    focus(polished_confirm.handle)
    settle(40)
    keys("<CR>")
    support.wait(function()
      return #fd.requests == 1
    end, 1500)
    fd.respond(1, { ok = true, status = "submitted" })
    support.wait(function()
      return #fake.learn_calls == 1
    end, 1500)
    local polish_payload = fake.learn_calls[1].payload
    support.eq(#polish_payload.segments, 2, "asr and polish_1 stages")
    support.eq(polish_payload.segments[1].stage, "asr", "asr stage")
    support.eq(polish_payload.segments[1].before, "用Neovim打开", "asr before")
    support.eq(polish_payload.segments[1].after, "请用Neovim打开", "asr after polish request")
    support.eq(#polish_payload.segments[1].applied, 1, "asr keeps applied")
    support.eq(polish_payload.segments[2].stage, "polish_1", "polish stage")
    support.eq(polish_payload.segments[2].before, "请使用Neovim打开", "polish before display")
    support.eq(polish_payload.segments[2].after, "请使用Neovim打开", "model rewrite not human diff")
    support.eq(#polish_payload.segments[2].applied, 0, "polish has no applied")

    provider.select_provider_interactive = saved_provider.select_provider_interactive
    provider.get_default_provider = saved_provider.get_default_provider
    provider.set_default_provider = saved_provider.set_default_provider
    provider.process_text = saved_provider.process_text

    target_mod.snapshot = saved_target.snapshot
    target_mod.revalidate = saved_target.revalidate
    target_mod.preview = saved_target.preview
    target_mod.list_candidates = saved_target.list_candidates
    target_mod.release_auth = saved_target.release_auth
    package.loaded["s2t.output.dispatch"] = saved_dispatch
  end, debug.traceback)

  doubao.transcribe_wav = saved_doubao
  confirm_mod.open = original_confirm_open
  compare_mod.open = original_compare_open
  package.loaded["s2t.memory.client"] = original_client_loaded or real_client
  support.configure({ memory = { mode = "off" } })
  if not ok then
    error(err)
  end
end

local function await(fn, timeout)
  local done, ok, err, response = false, nil, nil, nil
  fn(function(a, b, c)
    done = true
    ok, err, response = a, b, c
  end)
  support.wait(function()
    return done
  end, timeout or 3000)
  return ok, err, response
end

local function main_real_cli()
  local bin = vim.env.S2T_MEMORY_BIN
  if not bin or bin == "" then
    bin = vim.fn.fnamemodify(vim.fn.getcwd() .. "/../s2t-memory/target/release/s2t-memory", ":p")
  end
  if vim.fn.executable(bin) ~= 1 then
    print("SKIP memory real CLI (set S2T_MEMORY_BIN or build sibling s2t-memory release binary)")
    return
  end
  local client = require("s2t.memory.client")
  local data_dir = support.root .. "/memory-real"
  local cfg = {
    bin = bin,
    data_dir = data_dir,
    timeout_ms = 1500,
    learn_timeout_ms = 3000,
    manage_timeout_ms = 3000,
  }

  local ok, err, init_res = await(function(cb)
    client.init(cfg, cb)
  end)
  support.truthy(ok, "real CLI init succeeded: " .. tostring(err and err.code))
  support.eq(init_res.schema_version, 1, "real init schema version")
  support.truthy(type(init_res.db_generation) == "string" and init_res.db_generation ~= "",
    "real init generation")
  local generation = init_res.db_generation

  ok, err = await(function(cb)
    client.memory(cfg, { "add", "--source", "牛维姆", "--target", "Neovim", "--state", "active" }, cb)
  end)
  support.truthy(ok, "real add 牛维姆: " .. tostring(err and err.code))
  ok, err = await(function(cb)
    client.memory(cfg, { "add", "--source", "Go", "--target", "Golang", "--state", "active" }, cb)
  end)
  support.truthy(ok, "real add Go: " .. tostring(err and err.code))
  ok, err = await(function(cb)
    client.memory(cfg, { "add", "--source", "狗", "--target", "Dog", "--state", "active" }, cb)
  end)
  support.truthy(ok, "real add single grapheme: " .. tostring(err and err.code))

  local raw_text = "用牛维姆打开狗 Google Go /tmp/牛维姆"
  local ok_correct, err_correct, corrected = await(function(cb)
    client.correct(cfg, { text = raw_text, observe = false }, cb)
  end)
  support.truthy(ok_correct, "real active correct succeeded: " .. tostring(err_correct and err_correct.code))
  support.eq(corrected.text, "用Neovim打开狗 Google Golang /tmp/牛维姆",
    "real active applies term, protects Google/single grapheme/path")
  support.eq(#corrected.applied, 2, "real active returns applied refs for legitimate hits")
  support.eq(corrected.db_generation, generation, "real active generation matches")

  local ok_observe, err_observe, observed = await(function(cb)
    client.correct(cfg, { text = raw_text, observe = true }, cb)
  end)
  support.truthy(ok_observe, "real observe succeeded: " .. tostring(err_observe and err_observe.code))
  support.eq(observed.text, raw_text, "real observe never changes text")
  support.eq(#observed.applied, 0, "real observe has no applied")
  support.eq(observed.db_generation, generation, "real observe generation matches")
  support.eq(observed.not_ready, false, "real observe ready")

  for _, protected_text in ipairs({ "/tmp/牛维姆", "cat 牛维姆", "token=牛维姆" }) do
    local ok_p, err_p, res_p = await(function(cb)
      client.correct(cfg, { text = protected_text, observe = false }, cb)
    end)
    support.truthy(ok_p, "real protected correct succeeded: " .. tostring(err_p and err_p.code))
    support.eq(res_p.text, protected_text, "real protected unchanged: " .. protected_text)
    support.eq(#res_p.applied, 0, "real protected no applied: " .. protected_text)
  end

  local session_mod = require("s2t.memory.session")
  local session = session_mod.new({
    utterance_id = "u-real-cli",
    event_id = "e-real-cli",
    created_at = session_mod.utc_now(),
  })
  session:on_correct_result({
    v = 1,
    text = "用克劳德扣打开",
    applied = {},
    db_generation = generation,
    not_ready = false,
  }, "observe")
  session:set_before("用克劳德扣打开")
  local payload = session:finalize_payload("用Claude Code打开")
  support.truthy(payload ~= nil, "real session built learn payload")
  local ok_learn, err_learn, learn_res = await(function(cb)
    client.learn(cfg, payload, cb)
  end, 4000)
  support.truthy(ok_learn, "real learn succeeded: " .. tostring(err_learn and err_learn.code))
  support.eq(learn_res.duplicate, false, "real learn first request not duplicate")
  support.eq(learn_res.candidates, 1, "real learn found one candidate")

  local ok_review, err_review, review = await(function(cb)
    client.memory(cfg, { "review" }, cb)
  end)
  support.truthy(ok_review, "real review succeeded: " .. tostring(err_review and err_review.code))
  local pending_rule = nil
  for _, rule in ipairs(review.rules or {}) do
    if rule.source == "克劳德扣" and rule.target == "Claude Code" then
      pending_rule = rule
      break
    end
  end
  support.truthy(pending_rule ~= nil, "real review lists learned pending rule")
  support.eq(pending_rule.state, "pending", "real learned rule starts pending")

  local ok_approve, err_approve = await(function(cb)
    client.memory(cfg, { "approve", pending_rule.id }, cb)
  end)
  support.truthy(ok_approve, "real approve succeeded: " .. tostring(err_approve and err_approve.code))
  local ok_final, err_final, final_corrected = await(function(cb)
    client.correct(cfg, { text = "用克劳德扣打开", observe = false }, cb)
  end)
  support.truthy(ok_final, "real final correct succeeded: " .. tostring(err_final and err_final.code))
  support.eq(final_corrected.text, "用Claude Code打开", "real approved rule applies after process restart")
  print("PASS memory real CLI")
end

local ok_fake, err_fake = xpcall(main_fake, debug.traceback)
local ok_real, err_real = xpcall(main_real_cli, debug.traceback)
support.configure({ memory = { mode = "off" } })
if not ok_fake then
  error(err_fake)
end
if not ok_real then
  error(err_real)
end
