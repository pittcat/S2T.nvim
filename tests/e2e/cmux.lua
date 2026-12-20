-- Offline headless end-to-end suite for cmux integration.
-- Default mode uses only fixed fixtures and never calls a real cmux socket or
-- cloud services. Set S2T_CMUX_LIVE=1 inside a dedicated cmux workspace to also
-- run the read-only live connectivity check.
local support = dofile("tests/support.lua")
local fixture_cli = vim.fn.fnamemodify("tests/fixtures/cmux.lua", ":p")
support.configure({ output = { cmux = { enabled = false, cli = fixture_cli, dispatch_timeout_ms = 2000 } } })

local function settle(ms)
  vim.wait(ms or 30, function() return false end)
end

local function keys(seq)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(seq, true, false, true), "x", false)
end

local function main()
  local log_path = support.root .. "/e2e-cmux-cli.log"
  vim.fn.delete(log_path)
  vim.env.S2T_CMUX_FIXTURE_LOG = log_path
  vim.env.S2T_CMUX_FIXTURE_TOPOLOGY = '{"workspaces":[],"screens":[],"panes":[],"tabs":[],"terminals":[]}'

  -- Fixed transcription sample used by the offline voice-path simulation.
  local SAMPLE = "S2T 离线固定样本 4827\\n第二行"
  support.eq(type(SAMPLE), "string", "fixed transcription sample loaded")

  -- 1. Plugin loads and registers commands without cmux/cloud credentials and does not call cmux.
  local ok_setup, cfg = pcall(function()
    require("s2t").setup({
      output = { cmux = { enabled = false, cli = fixture_cli } },
      audio = { save_audio_files = true },
      system_notify = { enabled = false },
    })
    return require("s2t.config").get()
  end)
  support.truthy(ok_setup, "plugin setup works offline")
  support.eq(cfg.output.cmux.enabled, false, "cmux integration default/offline disabled")
  local commands = vim.api.nvim_get_commands({})
  for _, name in ipairs({ "S2TRecord", "S2TTarget", "S2TTargetInfo", "S2TTargetClear", "S2TCancel" }) do
    support.truthy(commands[name] ~= nil, "command registered: " .. name)
  end
  support.eq(support.read_file(log_path), nil, "setup/registration made zero cmux calls")

  assert(support.ensure_nui(), "nui.nvim required for offline confirm flow")
  require("s2t.init").setup_autocmds()

  local confirm_mod = require("s2t.ui.nui.confirm")
  local orig_open = confirm_mod.open
  local opened = {}
  confirm_mod.open = function(opts)
    local h = orig_open(opts)
    table.insert(opened, { handle = h, opts = opts })
    return h
  end

  local doubao = require("s2t.ai.doubao")
  local saved_doubao = doubao.transcribe_wav
  local last_doubao_opts = nil
  doubao.transcribe_wav = function(_, opts)
    last_doubao_opts = opts
    return { cancel = function() end }
  end

  local orch = require("s2t.core.orchestrator")
  local ok, err = xpcall(function()
    -- 2. Local workflow with integration off: fixed sample pasted via Enter and Ctrl-S,
    -- copy + cancel make no remote calls.
    vim.cmd("enew!")
    local buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "start" })
    vim.api.nvim_win_set_cursor(0, { 1, 5 })
    local wav = support.root .. "/e2e-fixed.wav"
    support.write_file(wav, "RIFF-fixed")

    orch.transcribe_wav(wav)
    support.wait(function() return last_doubao_opts ~= nil end, 1000)
    last_doubao_opts.on_final(SAMPLE, { duration = 0.5 })
    support.wait(function() return #opened == 1 end, 1500)
    support.eq(opened[1].opts.remote, nil, "local mode has no remote target despite binding absent")
    vim.api.nvim_set_current_win(opened[1].handle.winid)
    keys("<CR>")
    support.wait(function() return not opened[1].handle.is_alive() end, 1000)
    support.wait(function()
      return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):find(SAMPLE, 1, true) ~= nil
    end, 1000)
    support.truthy(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):find(SAMPLE, 1, true),
      "local Enter pasted fixed sample verbatim")

    vim.cmd("enew!")
    local buf2 = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(buf2, 0, -1, false, { "second" })
    last_doubao_opts = nil
    orch.transcribe_wav(wav)
    support.wait(function() return last_doubao_opts ~= nil end, 1000)
    last_doubao_opts.on_final("第二段本地文本", { duration = 0.4 })
    support.wait(function() return #opened == 2 end, 1500)
    vim.api.nvim_set_current_win(opened[2].handle.winid)
    keys("<C-s>")
    support.wait(function() return #opened == 2 and not opened[2].handle.is_alive() end, 1000)
    support.wait(function()
      return table.concat(vim.api.nvim_buf_get_lines(buf2, 0, -1, false), "\n"):find("第二段本地文本", 1, true) ~= nil
    end, 1000)
    support.truthy(table.concat(vim.api.nvim_buf_get_lines(buf2, 0, -1, false), "\n"):find("第二段本地文本", 1, true),
      "local Ctrl-S pasted text")

    vim.cmd("enew!")
    local buf3 = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(buf3, 0, -1, false, { "unchanged" })
    last_doubao_opts = nil
    orch.transcribe_wav(wav)
    support.wait(function() return last_doubao_opts ~= nil end, 1000)
    last_doubao_opts.on_final("复制取消文本", { duration = 0.2 })
    support.wait(function() return #opened == 3 end, 1500)
    vim.api.nvim_set_current_win(opened[3].handle.winid)
    keys("y")
    settle(20)
    support.eq(vim.fn.getreg("+"), "复制取消文本", "local y copies text")
    keys("q")
    support.wait(function() return not opened[3].handle.is_alive() end, 1000)
    settle(30)
    support.eq(vim.api.nvim_buf_get_lines(buf3, 0, -1, false)[1], "unchanged", "local cancel leaves buffer unchanged")
    support.eq(support.read_file(log_path), nil, "local workflow made zero cmux calls")

    -- 2b. Local polish path (history replay) remains local and applies after compare accept.
    local compare_mod = require("s2t.ui.nui.compare")
    local orig_compare_open = compare_mod.open
    local compares = {}
    compare_mod.open = function(compare_opts)
      local h = orig_compare_open(compare_opts)
      table.insert(compares, { handle = h, opts = compare_opts })
      return h
    end
    local provider_mod = require("s2t.ai.provider")
    local saved_provider = {
      select_provider_interactive = provider_mod.select_provider_interactive,
      get_default_provider = provider_mod.get_default_provider,
      set_default_provider = provider_mod.set_default_provider,
      process_text = provider_mod.process_text,
    }
    local polish_opts = nil
    provider_mod.select_provider_interactive = function() return "deepseek" end
    provider_mod.get_default_provider = function() return "deepseek" end
    provider_mod.set_default_provider = function() end
    provider_mod.process_text = function(text, _, opts)
      polish_opts = opts
      return { cancel = function() end }
    end
    vim.cmd("enew!")
    local polish_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(polish_buf, 0, -1, false, { "本地润色起点" })
    vim.api.nvim_win_set_cursor(0, { 1, 6 })
    orch.polish_from_history({ id = "local-history-1", text = "历史原文" })
    support.wait(function() return polish_opts ~= nil end, 1000)
    polish_opts.on_success({
      original_text = "历史原文",
      output_text = "本地润色结果",
      model = "fake",
      usage = {},
    })
    support.wait(function() return #compares == 1 end, 1500)
    support.eq(compares[1].opts.target_label, nil, "local polish compare has no remote target border")
    vim.api.nvim_set_current_win(compares[1].handle.winid)
    keys("<CR>")
    support.wait(function()
      return table.concat(vim.api.nvim_buf_get_lines(polish_buf, 0, -1, false), "\n"):find("本地润色结果", 1, true) ~= nil
    end, 1000)
    support.truthy(table.concat(vim.api.nvim_buf_get_lines(polish_buf, 0, -1, false), "\n"):find("本地润色结果", 1, true),
      "local polish applied to origin buffer")
    support.eq(support.read_file(log_path), nil, "local polish made zero cmux calls")

    -- Local selection polish (visual range) remains local and applies to the selected range.
    vim.cmd("enew!")
    local sel_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(sel_buf, 0, -1, false, { "abcdef", "second" })
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    polish_opts = nil
    vim.api.nvim_feedkeys("vlll", "nx", false)
    orch.polish_interactive()
    support.wait(function() return polish_opts ~= nil end, 1000)
    polish_opts.on_success({
      original_text = "abcd",
      output_text = "选区润色",
      model = "fake",
      usage = {},
    })
    support.wait(function() return #compares == 2 end, 1500)
    support.eq(compares[2].opts.target_label, nil, "selection polish compare local")
    vim.api.nvim_set_current_win(compares[2].handle.winid)
    keys("<CR>")
    support.wait(function()
      return vim.api.nvim_buf_get_lines(sel_buf, 0, -1, false)[1] == "选区润色ef"
    end, 1000)
    support.eq(vim.api.nvim_buf_get_lines(sel_buf, 0, -1, false)[1], "选区润色ef",
      "local selection polish replaced selected range only")
    support.eq(support.read_file(log_path), nil, "local selection polish made zero cmux calls")
    compare_mod.open = orig_compare_open
    provider_mod.select_provider_interactive = saved_provider.select_provider_interactive
    provider_mod.get_default_provider = saved_provider.get_default_provider
    provider_mod.set_default_provider = saved_provider.set_default_provider
    provider_mod.process_text = saved_provider.process_text

    -- 3. Enabled integration + fixture cmux CLI/topology: target binding/preview works offline
    -- and never emits focus-changing commands. Production adapters stay blocked.
    support.configure({
      output = { cmux = { enabled = true, cli = fixture_cli, dispatch_timeout_ms = 2000 } },
    })
    local target = require("s2t.core.target")
    target.reset()
    local topology = {
      snapshot = {
        workspaces = {
          { id = "ws_11111111000040008000000000000001", index = 0, name = "E2E Dedicated",
            focused = false, extra = { key = "11111111-0000-4000-8000-000000000001" } },
        },
        screens = {
          { id = "screen_10000000000040008000000000000001",
            workspace_id = "ws_11111111000040008000000000000001", index = 0, focused = false,
            layout = {
              active_pane_id = "pane_20000000000040008000000000000001",
              zoomed_pane_id = nil,
              root = {
                kind = "split",
                first = { kind = "leaf", pane_id = "pane_20000000000040008000000000000001",
                  tab_ids = { "tab_claude" }, active_tab_id = "tab_claude" },
                second = { kind = "leaf", pane_id = "pane_20000000000040008000000000000002",
                  tab_ids = { "tab_codex" }, active_tab_id = "tab_codex" },
              },
            } },
        },
        panes = {
          { id = "pane_20000000000040008000000000000001", screen_id = "screen_10000000000040008000000000000001",
            focused = false, zoomed = false },
          { id = "pane_20000000000040008000000000000002", screen_id = "screen_10000000000040008000000000000001",
            focused = false, zoomed = false },
        },
        tabs = {
          { id = "tab_claude", index = 0, pane_id = "pane_20000000000040008000000000000001",
            content_id = "cccc0001-0000-4000-8000-000000000002",
            content_kind = "terminal", name = "Claude Code", focused = true },
          { id = "tab_codex", index = 0, pane_id = "pane_20000000000040008000000000000002",
            content_id = "dddd0001-0000-4000-8000-000000000003",
            content_kind = "terminal", name = "Codex", focused = true },
        },
        terminals = {
          { id = "cccc0001-0000-4000-8000-000000000002", tab_id = "tab_claude", title = "Claude Code" },
          { id = "dddd0001-0000-4000-8000-000000000003", tab_id = "tab_codex", title = "Codex" },
        },
      },
      identify = {
        caller = {
          terminal_id = "aaaa0001-0000-4000-8000-000000000001",
          pane = "pane_20000000000040008000000000000001",
          screen = "screen_10000000000040008000000000000001",
          tab = "tab_claude",
          workspace = "ws_11111111000040008000000000000001",
        },
      },
      windows = {
        {
          id = "win-1", key_window = true, visible = true,
          workspace = "ws_11111111000040008000000000000001",
          focused_pane = "pane_20000000000040008000000000000001",
          workspaces = { "ws_11111111000040008000000000000001" },
        },
      },
    }
    vim.env.S2T_CMUX_FIXTURE_TOPOLOGY = vim.json.encode(topology.snapshot)
    vim.env.S2T_CMUX_FIXTURE_IDENTIFY = vim.json.encode(topology.identify)
    vim.env.S2T_CMUX_FIXTURE_WINDOW_LIST = vim.json.encode(topology.windows)
    vim.env.S2T_CMUX_FIXTURE_SNAPSHOT_EXIT = ""
    vim.env.S2T_CMUX_FIXTURE_IDENTIFY_EXIT = ""
    vim.env.S2T_CMUX_FIXTURE_WINDOW_LIST_EXIT = ""
    vim.env.S2T_CMUX_FIXTURE_WORKSPACE_LIST_EXIT = ""
    vim.env.S2T_CMUX_FIXTURE_FLASH_FAIL = nil
    vim.env.S2T_CMUX_FIXTURE_FLASH_RAN_FALSE = nil
    local session_list = {
      { agent = "claude", surface_id = "cccc0001-0000-4000-8000-000000000002", session_id = "sess-e2e-claude", status = "idle" },
      { agent = "codex", surface_id = "dddd0001-0000-4000-8000-000000000003", session_id = "pid:222", status = "unknown" },
    }
    local list_done, list_res = false, nil
    target.list_candidates({ force = true, sessions = session_list }, function(res)
      list_res = res
      list_done = true
    end)
    support.wait(function() return list_done end, 3000)
    support.eq(#list_res.candidates, 2, "offline candidate selection returns agents only")
    local claude_c = list_res.candidates[1]
    local codex_c = list_res.candidates[2]
    support.eq(claude_c.agent, "claude", "first candidate claude")
    support.eq(codex_c.agent, "codex", "second candidate codex")
    support.truthy(claude_c.label ~= codex_c.label, "candidate labels distinct")
    local tab = vim.api.nvim_get_current_tabpage()
    assert(target.bind(tab, claude_c))
    local preview_done, preview_res = false, nil
    target.preview(target.snapshot(tab), { force = true, flash = true }, function(res)
      preview_res = res
      preview_done = true
    end)
    support.wait(function() return preview_done end, 3000)
    support.eq(preview_res.flashed, true, "offline fixture preview flash")
    local cmux_log = support.read_file(log_path) or ""
    local saw_snapshot, saw_flash = false, false
    for line in cmux_log:gmatch("[^\n]+") do
      local call = vim.json.decode(line)
      local joined = table.concat(call.args or {}, " ")
      if joined:find("session current snapshot", 1, true) then saw_snapshot = true end
      if joined:find("action run triggerFlash", 1, true) then saw_flash = true end
      support.truthy(not joined:find("tree", 1, true)
        and not joined:find("trigger-flash", 1, true)
        and not joined:find("id-format", 1, true)
        and not joined:find("focus-", 1, true)
        and not joined:find("select-workspace", 1, true),
        "offline fixture used only cmux 2.x read/flash commands")
    end
    support.truthy(saw_snapshot, "offline e2e used snapshot topology command")
    support.truthy(saw_flash, "offline e2e used targeted triggerFlash action")
    local claude_mod = require("s2t.output.claude")
    local codex_mod = require("s2t.output.codex")
    support.eq(claude_mod.supported, true, "Claude in-session plugin receiver enabled")
    support.eq(claude_mod.channel, "plugin-function-hooks", "Claude receiver channel")
    support.eq(codex_mod.supported, false, "Codex live delivery stays blocked")

    -- 4. Explicit live entry: only runs when enabled inside a dedicated cmux workspace.
    if vim.env.S2T_CMUX_LIVE == "1" then
      local cmux = require("s2t.output.cmux")
      local live_done, live_res = false, nil
      cmux.fetch_topology({ force = true, cli = "cmux", timeout_ms = 3000 }, function(res)
        live_res = res
        live_done = true
      end)
      support.wait(function() return live_done end, 5000)
      support.truthy(live_res and live_res.ok, "live cmux topology readable: "
        .. tostring(live_res and live_res.error))
      support.truthy(#live_res.parsed.targets > 0, "live cmux topology non-empty")
      print("PASS live cmux topology read-only connectivity (real delivery remains blocked by U1)")
    else
      print("SKIP live cmux (set S2T_CMUX_LIVE=1 inside a dedicated cmux workspace)")
    end
  end, debug.traceback)

  confirm_mod.open = orig_open
  doubao.transcribe_wav = saved_doubao
  target = nil
  require("s2t.core.target").reset()
  if not ok then
    error(err)
  end
end

main()
print("PASS e2e cmux offline suite")
