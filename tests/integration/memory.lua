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
    confirm_calls = {},
    learn_calls = {},
    memory_calls = {},
    read_calls = {},
    init_calls = {},
    correct_cancelled = 0,
    correct_handler = nil,
  }
  function fake.reset()
    fake.correct_calls = {}
    fake.confirm_calls = {}
    fake.confirm_error_code = nil
    fake.learn_calls = {}
    fake.memory_calls = {}
    fake.read_calls = {}
    fake.format_calls = {}
    fake.correct_cancelled = 0
    fake.correct_handler = nil
    fake.learn_result = nil
    fake.analyze_result = nil
    fake.analyze_calls = {}
    fake.split_rules = nil
    fake.split_preview_applicable = true
  end
  function fake.init(cfg, cb)
    table.insert(fake.init_calls, vim.deepcopy(cfg))
    if cb then
      cb(true, nil, {
        v = 1,
        ok = true,
        protocol_version = 1,
        schema_version = 3,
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
        if fake.learn_result then
          cb(true, nil, vim.deepcopy(fake.learn_result))
          return
        end
        cb(true, nil, {
          v = 1,
          duplicate = false,
          stale_generation = false,
          stale_event = false,
          candidates = 0,
          paused = 0,
          conflicts = 0,
          feedback = { kept = 0, reverted = 0, competing = 0, unknown = 0 },
          skipped = {},
        })
      end)
    end
    return { cancel = function() end }
  end
  function fake.analyze(cfg, payload, cb)
    fake.analyze_calls = fake.analyze_calls or {}
    table.insert(fake.analyze_calls, vim.deepcopy(payload))
    if cb then
      vim.schedule(function()
        cb(true, nil, vim.deepcopy(fake.analyze_result or {
          v = 1, mode = "suggest", enhancement = "available",
          raw_changes = {}, decisions = {},
        }))
      end)
    end
    return { cancel = function() end }
  end
  function fake.format(cfg, payload, cb)
    fake.format_calls = fake.format_calls or {}
    table.insert(fake.format_calls, {
      cfg = vim.deepcopy(cfg),
      payload = vim.deepcopy(payload),
    })
    if cb then
      vim.schedule(function()
        if payload.text == "用Neovim写代码" then
          cb(true, nil, {
            v = 1,
            status = "ok",
            text = "用 Neovim 写代码",
            edits = {
              { start = 3, ["end"] = 3, replacement = " " },
              { start = 9, ["end"] = 9, replacement = " " },
            },
          })
        else
          cb(true, nil, { v = 1, status = "ok", text = payload.text, edits = {} })
        end
      end)
    end
    return { cancel = function() end }
  end
  function fake.memory(cfg, argv, payload, cb)
    if type(payload) == "function" and cb == nil then
      cb = payload
      payload = nil
    end
    table.insert(fake.memory_calls, {
      cfg = vim.deepcopy(cfg),
      argv = vim.deepcopy(argv),
      payload = vim.deepcopy(payload),
    })
    if cb then
      vim.schedule(function()
        local action = type(argv) == "table" and argv[1] or nil
        if action == "review" and vim.tbl_contains(argv, "--group-by-term") then
          cb(true, nil, {
            v = 1,
            ok = true,
            groups = {
              {
                target = "Neovim",
                risk = true,
                total_votes = 2,
                total_occurrences = 3,
                max_days = 1,
                aliases = {
                  {
                    id = "r-1",
                    source = "牛维姆",
                    target = "Neovim",
                    state = "paused",
                    revision = 2,
                    votes = 2,
                    days = 1,
                    risk = true,
                    risk_reasons = { "paused" },
                    match_mode = "normalized",
                    recommended_match_mode = "normalized",
                    recommendation_reason = "explicit_multi_word_boundary",
                    recommendation_risk = "short_ascii_word_may_change_natural_language",
                    coverage_examples = { "OPEN CODE", "Open-Code" },
                    not_covered_examples = { "protected_spans" },
                    conflicts = {
                      {
                        rule_id = "r-2", source = "牛维姆", target = "OtherTerm",
                        state = "active", revision = 1, match_mode = "exact",
                      },
                    },
                  },
                },
              },
            },
          })
          return
        elseif action == "approve-batch" then
          cb(true, nil, {
            v = 1,
            ok = true,
            approved = {
              {
                id = "r-1", source = "牛维姆", target = "Neovim", state = "active",
                revision = 3, match_mode = "normalized",
              },
            },
          })
          return
        elseif action == "preview" then
          cb(true, nil, {
            v = 1,
            ok = true,
            preview = {
              source = "go", target = "Go", match_mode = "case_insensitive",
              db_generation = "g-test", recommended_match_mode = "exact",
              recommendation_reason = "short_ascii_word",
              recommendation_risk = "short_ascii_word_may_change_natural_language",
              coverage_examples = { "go" }, not_covered_examples = { "GO" },
              simulated = false, sample_text = "please go",
              baseline = { text = "please go", applied = {}, diagnostics = {} },
              proposed = {
                text = "please Go",
                applied = {
                  {
                    occurrence_id = "occ-preview-rule-7-9", rule_id = "preview-rule",
                    revision = 1, from = "go", to = "Go",
                    source_bytes = { 7, 9 }, display_bytes = { 7, 9 },
                  },
                },
                diagnostics = {
                  {
                    rule_id = "preview-rule", revision = 1, match_mode = "case_insensitive",
                    rule_source = "go", rule_target = "Go", source_bytes = { 7, 9 },
                    from = "go", to = "Go", reason = "matched", applied = true,
                  },
                },
              },
              conflicts = {},
              short_word_risk = true,
              preview_required = true,
              preview_token = "ptok-preview",
            },
          })
          return
        elseif action == "mode-preview" then
          cb(true, nil, {
            v = 1,
            ok = true,
            manifest = {
              v = 1,
              kind = "s2t-memory-mode-manifest",
              db_generation = "g-test",
              exported_at = "2026-12-22T02:00:00Z",
              entries = {
                {
                  rule_id = "r-1", expected_revision = 1, source = "Open Code",
                  target = "Opencode", old_mode = "exact", new_mode = "normalized",
                  recommended_mode = "normalized",
                  recommendation_reason = "explicit_multi_word_boundary",
                  conflicts = {}, selected = true,
                },
              },
              skipped = {
                {
                  rule_id = "r-short", reason = "short_word_kept_exact",
                  match_mode = "exact", recommended_mode = "exact",
                },
              },
              samples = {
                samples = 2, changed_sentences = 1, baseline_hits = 0, proposed_hits = 1,
                new_hits = 1, ambiguous_candidates = 0, protected_candidates = 0,
                boundary_rejected_candidates = 0, annotated_samples = 1,
                sentence_accuracy_before = 0, sentence_accuracy_after = 1,
                before_correct_after_wrong_lines = {},
              },
            },
          })
          return
        elseif action == "mode-apply" then
          cb(true, nil, {
            v = 1,
            ok = true,
            applied = {
              {
                rule_id = "r-1", old_mode = "exact", new_mode = "normalized",
                previous_revision = 1, new_revision = 2,
              },
            },
            reverse_manifest = {
              v = 1,
              kind = "s2t-memory-mode-manifest",
              db_generation = "g-test",
              exported_at = "2026-12-22T02:00:00Z",
              entries = {
                {
                  rule_id = "r-1", expected_revision = 2, source = "Open Code",
                  target = "Opencode", old_mode = "normalized", new_mode = "exact",
                  recommended_mode = "normalized",
                  recommendation_reason = "explicit_multi_word_boundary",
                  conflicts = {}, selected = true,
                },
              },
              skipped = {},
            },
          })
          return
        elseif action == "dictionary" and argv[2] == "import" then
          cb(true, nil, {
            v = 1,
            ok = true,
            applied = false,
            name = "demo",
            scope = "personal",
            total = 2,
            valid = 2,
            invalid = {},
            duplicates = {},
            conflicts = {},
            pending_add = 2,
            pending_remove = 0,
            unchanged = false,
            preview_token = "dtok-preview",
            rule_suggestions = {
              {
                source = "github", target = "GitHub",
                recommended_match_mode = "case_insensitive",
                reason = "case_normalization",
                source_origin = "lowercase_standard_term",
                coverage_examples = { "github", "GitHub" },
                not_covered_examples = {},
                confirmation_required = true,
              },
            },
          })
          return
        elseif action == "policy" then
          cb(true, nil, {
            v = 1,
            ok = true,
            policy = { mode = "shadow", version = "dynamic-v2", updated_at = "2026-12-20T00:00:00Z" },
            demoted = 0,
          })
          return
        elseif action == "list" and fake.split_rules and vim.tbl_contains(argv, "--state") then
          cb(true, nil, { v = 1, ok = true, rules = vim.deepcopy(fake.split_rules) })
          return
        elseif action == "split-preview" then
          local applicable = fake.split_preview_applicable ~= false
          local is_restore = vim.tbl_contains(argv, "--restore")
          cb(true, nil, {
            v = 1, ok = true,
            preview = {
              rule_id = "r-split", operation = is_restore and "restore" or "expand",
              db_generation = "g-test", expected_revision = 2,
              baseline_rule = { source = "Cmax", target = "DemoTerm", match_mode = "exact" },
              proposed_rule = { source = "C max", target = "DemoTerm", match_mode = "normalized" },
              coverage_examples = { "C max", "c-max" },
              not_covered_examples = { "C maximum" },
              simulated = true, sample_text = "用 C max",
              baseline = { text = "用 C max", applied = {}, diagnostics = {} },
              proposed = { text = "用 DemoTerm", applied = {}, diagnostics = {} },
              old_form_preserved = true, conflicts = {},
              blockers = applicable and {} or { { code = "conflict", rule_id = "r-other" } },
              applicable = applicable, preview_required = true,
              preview_token = applicable and "stok-ui-3" or nil,
            },
          })
          return
        elseif action == "split-apply" then
          local is_restore = vim.tbl_contains(argv, "--restore")
          cb(true, nil, {
            v = 1, ok = true,
            rule = {
              id = "r-split",
              source = is_restore and "Cmax" or "C max",
              target = "DemoTerm", state = "active", revision = 3,
              match_mode = is_restore and "exact" or "normalized",
            },
            previous_source = is_restore and "C max" or "Cmax",
            previous_match_mode = is_restore and "normalized" or "exact",
            previous_revision = 2, db_generation = "g-test",
            reverse = {
              rule_id = "r-split", expected_revision = 3,
              source = is_restore and "C max" or "Cmax",
              match_mode = is_restore and "normalized" or "exact",
              target = "DemoTerm",
            },
          })
          return
        elseif action == "export-hotwords" then
          cb(true, nil, {
            v = 1,
            ok = true,
            path = "/tmp/hotwords.txt",
            terms = 2,
          })
          return
        end
        cb(true, nil, {
          v = 1,
          ok = true,
          rules = {
            {
              id = "r-demo", state = "pending", revision = 1, source = "牛维姆",
              target = "Neovim", match_mode = "normalized",
              recommended_match_mode = "normalized",
              recommendation_reason = "explicit_multi_word_boundary",
              coverage_examples = { "牛维姆" },
              not_covered_examples = { "protected_spans" },
              conflicts = {},
            },
          },
        })
      end)
    end
    return { cancel = function() end }
  end
  fake.confirm_calls = {}
  fake.confirm_error_code = nil
  function fake.confirm(cfg, payload, cb)
    table.insert(fake.confirm_calls, {
      cfg = vim.deepcopy(cfg),
      payload = vim.deepcopy(payload),
    })
    if cb then
      vim.schedule(function()
        if fake.confirm_error_code then
          cb(false, { code = fake.confirm_error_code })
          return
        end
        cb(true, nil, {
          v = 1,
          ok = true,
          rule = {
            id = "r-confirmed",
            source = payload and payload.source or "兰途",
            target = payload and payload.target or "BlueMap",
            state = payload and payload.state or "active",
            revision = 2,
            match_mode = payload and payload.match_mode or "exact",
          },
        })
      end)
    end
    return { cancel = function() end }
  end
  function fake.command(cfg, argv, cb)
    table.insert(fake.read_calls, {
      cfg = vim.deepcopy(cfg),
      argv = vim.deepcopy(argv),
    })
    if cb then
      vim.schedule(function()
        local action = type(argv) == "table" and argv[1] or nil
        if action == "stats" then
          cb(true, nil, {
            v = 1,
            ok = true,
            policy = { mode = "shadow", version = "dynamic-v2" },
            window = { days = 30 },
            recordings = 2,
            observations = { votes = 2, occurrences = 3, pairs = 1 },
            feedback = { kept = 0, reverted = 0, competing = 0, unknown = 0 },
            rules = { pending = 1, active = 1, paused = 0, rejected = 0, disabled = 0 },
          })
          return
        elseif action == "evaluate" then
          cb(true, nil, {
            v = 1,
            ok = true,
            window = { days = 30 },
            active_policy = { mode = "shadow", version = "dynamic-v2" },
            recordings = 2,
            feedback = { kept = 0, reverted = 0, competing = 0, unknown = 0 },
            strategies = {
              {
                strategy = "dynamic-v2",
                active = true,
                decided = 2,
                consistent = 2,
                conflict = 0,
                unknown = 0,
                coverage = 2,
                excluded = 0,
                has_qualified_category = true,
                qualified_categories = { "term_like" },
              },
            },
          })
          return
        elseif action == "observations" then
          cb(true, nil, {
            v = 1,
            ok = true,
            window = { days = 30 },
            show_words = false,
            observations = {
              { category = "term_like", votes = 2, occurrences = 3, days = 1, state = "pending" },
            },
          })
          return
        elseif action == "explain" then
          cb(true, nil, {
            v = 1,
            ok = true,
            source = "牛维姆",
            status = "pending",
            reasons = { "pending_review" },
            pairs = {
              {
                target = "Neovim",
                category = "term_like",
                votes = 2,
                occurrences = 3,
                days = 1,
                rule = { id = "r-1", state = "pending", revision = 1 },
              },
            },
            rules = { { id = "r-1", state = "pending", revision = 1 } },
            competing_targets = {},
          })
          return
        end
        cb(true, nil, { v = 1, ok = true })
      end)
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

  local original_echo = vim.api.nvim_echo
  local echo_lines = {}
  vim.api.nvim_echo = function(chunks)
    for _, chunk in ipairs(chunks or {}) do
      table.insert(echo_lines, tostring(chunk[1] or ""))
    end
  end
  local function reset_echo()
    echo_lines = {}
  end
  local function wait_echo(pattern)
    support.wait(function()
      return table.concat(echo_lines, "\n"):find(pattern, 1, true) ~= nil
    end, 1000)
    return table.concat(echo_lines, "\n")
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

    fake.memory_calls = {}
    reset_echo()
    vim.cmd("S2TMemory review --group-by-term")
    support.wait(function()
      return #fake.memory_calls == 1
    end, 1000)
    support.eq(fake.memory_calls[1].argv, { "review", "--group-by-term" },
      "S2TMemory grouped review argv")
    local grouped_output = wait_echo("Neovim")
    support.truthy(grouped_output:find("paused", 1, true) ~= nil, "grouped review shows risk and state")
    support.truthy(grouped_output:find("mode=normalized", 1, true) ~= nil,
      "grouped review shows match mode")
    support.truthy(grouped_output:find("推荐=normalized", 1, true) ~= nil,
      "grouped review shows recommendation")
    support.truthy(grouped_output:find("冲突=r-2", 1, true) ~= nil,
      "grouped review shows potential conflicts")
    support.truthy(grouped_output:find("覆盖=OPEN CODE", 1, true) ~= nil,
      "grouped review shows coverage examples")

    fake.memory_calls = {}
    reset_echo()
    vim.cmd("S2TMemory list")
    support.wait(function()
      return #fake.memory_calls == 1
    end, 1000)
    local list_output = wait_echo("r-demo")
    support.truthy(list_output:find("mode=normalized", 1, true) ~= nil,
      "plain list shows match mode")
    support.truthy(list_output:find("推荐=normalized", 1, true) ~= nil,
      "plain list shows recommendation")

    fake.memory_calls = {}
    reset_echo()
    vim.cmd("S2TMemory approve-batch r-1@2 r-2@1 --confirm-conflict")
    support.wait(function()
      return #fake.memory_calls == 1
    end, 1000)
    support.eq(fake.memory_calls[1].argv, { "approve-batch", "--confirm-conflict" },
      "S2TMemory approve-batch argv")
    support.eq(fake.memory_calls[1].payload, {
      v = 1,
      confirm_conflict = true,
      items = {
        { id = "r-1", expected_revision = 2 },
        { id = "r-2", expected_revision = 1 },
      },
    }, "S2TMemory approve-batch stdin payload")
    wait_echo("r-1")

    fake.memory_calls = {}
    reset_echo()
    vim.cmd("S2TMemory approve-batch r-1")
    local invalid_output = wait_echo("approve-batch")
    support.eq(#fake.memory_calls, 0, "invalid approve-batch does not call CLI")
    support.truthy(invalid_output:find("revision", 1, true) ~= nil,
      "invalid approve-batch explains revision requirement")

    fake.memory_calls = {}
    reset_echo()
    vim.cmd("S2TMemory approve-batch r-1@2@normalized r-2@1 --match-mode case_insensitive --preview-token ptok-x --confirm-conflict")
    support.wait(function()
      return #fake.memory_calls == 1
    end, 1000)
    support.eq(fake.memory_calls[1].payload, {
      v = 1,
      confirm_conflict = true,
      items = {
        {
          id = "r-1", expected_revision = 2, match_mode = "normalized",
          preview_token = "ptok-x",
        },
        {
          id = "r-2", expected_revision = 1, match_mode = "case_insensitive",
          preview_token = "ptok-x",
        },
      },
    }, "S2TMemory approve-batch carries per-item mode and preview token")
    local batch_mode_output = wait_echo("mode=normalized")
    support.truthy(batch_mode_output:find("r-1", 1, true) ~= nil,
      "approve-batch output shows mode")

    fake.memory_calls = {}
    reset_echo()
    vim.cmd("S2TMemory approve-batch r-1@2 --match-mode weird")
    local bad_mode_output = wait_echo("match-mode")
    support.eq(#fake.memory_calls, 0, "invalid approve-batch mode does not call CLI")
    support.truthy(bad_mode_output:find("exact|case_insensitive|normalized", 1, true) ~= nil,
      "invalid match mode lists allowed values")

    fake.memory_calls = {}
    reset_echo()
    vim.cmd([[S2TMemory confirm add --db-generation g-1 --source "兰途" --target "BlueMap" --state pending --related r-1@2 --related r-2@3 --confirm-conflict --yes]])
    support.wait(function()
      return #fake.confirm_calls == 1
    end, 1000)
    support.eq(fake.confirm_calls[1].payload, {
      v = 1,
      action = "add",
      db_generation = "g-1",
      source = "兰途",
      target = "BlueMap",
      state = "pending",
      confirm_conflict = true,
      related_rules = {
        { id = "r-1", revision = 2 },
        { id = "r-2", revision = 3 },
      },
    }, "S2TMemory confirm add payload")
    local confirm_output = wait_echo("BlueMap")
    support.truthy(confirm_output:find("r-confirmed", 1, true) ~= nil, "confirm output shows rule id")

    fake.confirm_calls = {}
    reset_echo()
    vim.cmd([[S2TMemory confirm add --db-generation g-1 --source go --target Go --state active --match-mode case_insensitive --preview-token ptok-confirm --yes]])
    support.wait(function()
      return #fake.confirm_calls == 1
    end, 1000)
    support.eq(fake.confirm_calls[1].payload, {
      v = 1,
      action = "add",
      db_generation = "g-1",
      source = "go",
      target = "Go",
      state = "active",
      match_mode = "case_insensitive",
      preview_token = "ptok-confirm",
    }, "S2TMemory confirm add carries match_mode and preview_token")
    local confirm_mode_output = wait_echo("mode=case_insensitive")
    support.truthy(confirm_mode_output:find("r-confirmed", 1, true) ~= nil,
      "confirm output displays match mode")

    fake.confirm_calls = {}
    reset_echo()
    vim.cmd([[S2TMemory confirm approve --db-generation g-1 --rule-id r-9 --expected-revision 2 --expected-source "兰途" --expected-target "BlueMap" --yes]])
    support.wait(function()
      return #fake.confirm_calls == 1
    end, 1000)
    support.eq(fake.confirm_calls[1].payload, {
      v = 1,
      action = "approve",
      db_generation = "g-1",
      rule_id = "r-9",
      expected_revision = 2,
      expected_source = "兰途",
      expected_target = "BlueMap",
    }, "S2TMemory confirm approve payload")

    fake.confirm_calls = {}
    reset_echo()
    local confirm_invalid = nil
    vim.cmd([[S2TMemory confirm add --source "兰途" --target "BlueMap" --yes]])
    confirm_invalid = wait_echo("db-generation")
    support.eq(#fake.confirm_calls, 0, "confirm missing generation does not call CLI")
    support.truthy(confirm_invalid:find("S2T memory 失败", 1, true) ~= nil, "confirm missing generation reports error")

    fake.confirm_calls = {}
    reset_echo()
    vim.cmd([[S2TMemory confirm add --db-generation g-1 --source "兰途" --target "BlueMap" --related bad --yes]])
    local related_invalid = wait_echo("related")
    support.eq(#fake.confirm_calls, 0, "confirm bad related spec does not call CLI")
    support.truthy(related_invalid:find("ID@revision", 1, true) ~= nil, "bad related spec explains format")

    fake.confirm_calls = {}
    reset_echo()
    fake.confirm_error_code = "stale_generation"
    vim.cmd([[S2TMemory confirm add --db-generation old --source "兰途" --target "BlueMap" --yes]])
    local stale_output = wait_echo("stale_generation")
    support.truthy(stale_output:find("S2T memory 失败", 1, true) ~= nil, "stale confirm error surfaced")
    fake.confirm_error_code = nil

    fake.memory_calls = {}
    reset_echo()
    vim.cmd("S2TMemory policy --mode shadow")
    support.wait(function()
      return #fake.memory_calls == 1
    end, 1000)
    support.eq(fake.memory_calls[1].argv, { "policy", "--mode", "shadow" },
      "S2TMemory policy argv")
    local policy_output = wait_echo("mode=shadow")
    support.truthy(policy_output:find("dynamic-v2", 1, true) ~= nil,
      "policy output includes policy version")

    fake.memory_calls = {}
    reset_echo()
    vim.cmd("S2TMemory export-hotwords --output /tmp/hotwords.txt")
    support.wait(function()
      return #fake.memory_calls == 1
    end, 1000)
    support.eq(fake.memory_calls[1].argv, { "export-hotwords", "--output", "/tmp/hotwords.txt" },
      "S2TMemory export-hotwords argv")
    local hot_output = wait_echo("/tmp/hotwords.txt")
    support.truthy(hot_output:find("2", 1, true) ~= nil, "export-hotwords output includes term count")

    fake.read_calls = {}
    reset_echo()
    vim.cmd("S2TMemory stats")
    support.wait(function()
      return #fake.read_calls == 1
    end, 1000)
    support.eq(fake.read_calls[1].argv, { "stats" }, "S2TMemory stats read command argv")
    local stats_output = wait_echo("mode=shadow")
    support.truthy(stats_output:find("recordings=2", 1, true) ~= nil or
      stats_output:find("录音=2", 1, true) ~= nil, "stats output includes recording count")

    fake.read_calls = {}
    reset_echo()
    vim.cmd("S2TMemory evaluate")
    support.wait(function()
      return #fake.read_calls == 1
    end, 1000)
    support.eq(fake.read_calls[1].argv, { "evaluate" }, "S2TMemory evaluate read command argv")
    local eval_output = wait_echo("dynamic-v2")
    support.truthy(eval_output:find("decided=2", 1, true) ~= nil, "evaluate output includes strategy counts")

    fake.read_calls = {}
    reset_echo()
    vim.cmd("S2TMemory observations list")
    support.wait(function()
      return #fake.read_calls == 1
    end, 1000)
    support.eq(fake.read_calls[1].argv, { "observations", "list" },
      "S2TMemory observations read command argv")
    local obs_output = wait_echo("term_like")
    support.truthy(obs_output:find("votes=2", 1, true) ~= nil, "observations output includes votes")

    fake.read_calls = {}
    reset_echo()
    vim.cmd("S2TMemory explain --source 牛维姆")
    support.wait(function()
      return #fake.read_calls == 1
    end, 1000)
    support.eq(fake.read_calls[1].argv, { "explain", "--source", "牛维姆" },
      "S2TMemory explain read command argv")
    local explain_output = wait_echo("pending")
    support.truthy(explain_output:find("Neovim", 1, true) ~= nil, "explain output includes target")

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

    -- Scenario 3c: an adapter-local project_id rejected with not_found is
    -- retried once without project context so active rules still apply.
    support.configure({
      memory = {
        mode = "active",
        data_dir = support.root .. "/memory-project-retry",
        timeout_ms = 800,
      },
    })
    local retry_context = require("s2t.memory.context")
    retry_context._reset()
    local retry_project = retry_context.project_for_dir(vim.fn.getcwd())
    retry_context.set_project_cli_registered(retry_project.id, true)
    fake.reset()
    fake.correct_handler = function(payload, cb)
      vim.schedule(function()
        if payload.project_id then
          cb(false, { code = "not_found" }, nil)
        else
          cb(true, nil, {
            v = 1,
            text = "用Neovim打开",
            applied = { applied_ref },
            db_generation = "g-retry",
            not_ready = false,
          })
        end
      end)
    end
    local origin3c, base_open3c = start_transcribe("用牛维姆打开")
    support.wait(function()
      return #opened == base_open3c + 1
    end, 1500)
    support.eq(#fake.correct_calls, 2, "not_found triggers one retry without project")
    support.eq(fake.correct_calls[1].payload.project_id, retry_project.id,
      "first attempt carried local project id")
    support.eq(fake.correct_calls[2].payload.project_id, nil, "retry drops project id")
    support.eq(fake.correct_calls[2].payload.project_revision, nil, "retry drops project revision")
    support.eq(fake.correct_calls[2].payload.project_enabled, false, "retry disables project context")
    support.eq(retry_context.project_cli_registered(retry_project.id), false,
      "rejected project cached as not CLI-registered")
    local confirm3c = opened[#opened]
    support.eq(confirm3c.handle.get_buf_text(), "用Neovim打开", "retry applies corrected display")
    support.truthy(buf_text(origin3c) ~= nil, "retry origin buffer alive")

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

    -- Scenario 7: caller context (project/document/session terms) is passed to
    -- correct; suggestions display in the local confirm window and can be
    -- accepted once/always or rejected; smart format applies and can be undone;
    -- accepted suggestions and tool formatting are excluded from learn.
    support.configure({
      memory = {
        mode = "observe",
        data_dir = support.root .. "/memory-suggest",
        timeout_ms = 800,
        suggestions = true,
        smart_format = true,
      },
    })
    local context_mod = require("s2t.memory.context")
    context_mod._reset()
    local project = context_mod.project_for_dir(vim.fn.getcwd())
    context_mod.add_session_term(project.id, "兰途", "BlueMap")
    fake.reset()
    local suggestion_response = function(payload)
      return {
        v = 1,
        text = payload.text,
        applied = {},
        db_generation = "g-suggest",
        not_ready = false,
        suggestions = {
          {
            start = 3,
            ["end"] = 12,
            source = "牛维姆",
            target = "Neovim",
            matched_form = "牛维姆",
            matched_kind = "alias",
            support = "session",
            reasons = { "session_term" },
            score = 0.8,
          },
        },
      }
    end
    fake.correct_handler = function(payload, cb)
      vim.schedule(function()
        cb(true, nil, suggestion_response(payload))
      end)
    end

    local origin7 = make_origin()
    vim.api.nvim_buf_set_lines(origin7, 0, -1, false, {
      "Neovim（牛维姆）与 Banana API 的 Banana 配置",
    })
    local base_open7 = #opened
    last_doubao_opts = nil
    orch.transcribe_wav(wav_path, { local_only = true })
    support.wait(function()
      return last_doubao_opts ~= nil
    end, 1000)
    last_doubao_opts.on_final("用牛维姆写代码", { duration = 0.5 })
    support.wait(function()
      return #opened == base_open7 + 1
    end, 1500)
    support.wait(function()
      return #fake.correct_calls == 1
    end, 1000)

    local correct7 = fake.correct_calls[1].payload
    support.eq(correct7.project_id, project.id, "project_id passed to correct")
    support.truthy(type(correct7.document_terms) == "table", "document terms passed")
    local doc_pair = nil
    for _, term in ipairs(correct7.document_terms or {}) do
      if term.target == "Neovim" then
        doc_pair = term
      end
    end
    support.truthy(doc_pair ~= nil and doc_pair.alias == "牛维姆", "document alias pair passed")
    support.eq(correct7.session_terms[1].source, "兰途", "session terms passed")
    support.eq(correct7.session_terms[1].target, "BlueMap", "session target passed")

    local confirm7 = opened[#opened]
    support.truthy(type(confirm7.opts.suggestions) == "table" and #confirm7.opts.suggestions == 1,
      "suggestions reach the confirm window")
    support.eq(confirm7.handle.get_buf_text(), "用牛维姆写代码", "observe keeps original text")
    local suggest_ns = vim.api.nvim_get_namespaces()["s2t-memory-suggestions"]
    support.truthy(suggest_ns ~= nil, "suggestion namespace exists")
    local suggest_marks = vim.api.nvim_buf_get_extmarks(confirm7.handle.bufnr, suggest_ns, 0, -1, {})
    support.eq(#suggest_marks, 1, "suggestion rendered as extmark")

    -- Accept once via the gs menu: text changes, no rule write, session term updates.
    local saved_ui_select = vim.ui.select
    local ui_select_script = { 1, 2 } -- first select: suggestion #1; second: 仅本次采纳
    local ui_select_step = 0
    vim.ui.select = function(items, opts, on_choice)
      ui_select_step = ui_select_step + 1
      on_choice(items[ui_select_script[ui_select_step]])
    end
    focus(confirm7.handle)
    settle(30)
    keys("gs")
    support.wait(function()
      return confirm7.handle.get_buf_text() == "用Neovim写代码"
    end, 1000)
    support.eq(ui_select_step, 2, "gs drives both select prompts")
    support.eq(#fake.confirm_calls, 0, "accept-once does not write a rule")
    local session_terms7 = context_mod.session_terms()
    local has_neovim_term = false
    for _, term in ipairs(session_terms7) do
      if term.source == "牛维姆" and term.target == "Neovim" then
        has_neovim_term = true
      end
    end
    support.truthy(has_neovim_term, "accepted suggestion refreshes the session term table")

    -- Smart format via gf applies edits; gu undoes them.
    keys("gf")
    support.wait(function()
      return confirm7.handle.get_buf_text() == "用 Neovim 写代码"
    end, 1000)
    support.eq(#fake.format_calls, 1, "gf calls the format command")
    keys("gu")
    support.wait(function()
      return confirm7.handle.get_buf_text() == "用Neovim写代码"
    end, 1000)

    -- Human edit on top, then accept: learn excludes the accepted suggestion.
    vim.api.nvim_buf_set_lines(confirm7.handle.bufnr, 0, -1, false, { "用Neovim写代码。" })
    keys("<CR>")
    support.wait(function()
      return #fake.learn_calls == 1
    end, 1500)
    local learn7 = fake.learn_calls[1].payload
    support.eq(learn7.segments[1].before, "用牛维姆写代码", "learn before is displayed text")
    support.eq(learn7.segments[1].after, "用牛维姆写代码。", "accepted suggestion excluded from learn")
    support.eq(learn7.project_id, project.id, "learn payload carries project_id")
    vim.ui.select = saved_ui_select

    -- Accept always writes a rule via memory confirm add.
    fake.reset()
    fake.correct_handler = function(payload, cb)
      vim.schedule(function()
        cb(true, nil, suggestion_response(payload))
      end)
    end
    context_mod.add_session_term(project.id, "兰途", "BlueMap")
    local origin7b = make_origin()
    local base_open7b = #opened
    last_doubao_opts = nil
    orch.transcribe_wav(wav_path, { local_only = true })
    support.wait(function()
      return last_doubao_opts ~= nil
    end, 1000)
    last_doubao_opts.on_final("用牛维姆写代码", { duration = 0.5 })
    support.wait(function()
      return #opened == base_open7b + 1
    end, 1500)
    local confirm7b = opened[#opened]
    ui_select_script = { 1, 1 } -- suggestion #1, then 总是采纳
    ui_select_step = 0
    vim.ui.select = function(items, opts, on_choice)
      ui_select_step = ui_select_step + 1
      on_choice(items[ui_select_script[ui_select_step]])
    end
    focus(confirm7b.handle)
    settle(30)
    keys("gs")
    support.wait(function()
      return #fake.confirm_calls == 1
    end, 1000)
    support.eq(fake.confirm_calls[1].payload.action, "add", "accept-always confirms an add")
    support.eq(fake.confirm_calls[1].payload.source, "牛维姆", "confirmed source")
    support.eq(fake.confirm_calls[1].payload.target, "Neovim", "confirmed target")
    support.eq(fake.confirm_calls[1].payload.db_generation, "g-suggest", "confirmed generation")
    support.eq(confirm7b.handle.get_buf_text(), "用Neovim写代码", "accept-always also applies text")
    vim.ui.select = saved_ui_select
    focus(confirm7b.handle)
    keys("q")

    -- Reject drives memory reject-suggestion.
    fake.reset()
    fake.correct_handler = function(payload, cb)
      vim.schedule(function()
        cb(true, nil, suggestion_response(payload))
      end)
    end
    context_mod.add_session_term(project.id, "兰途", "BlueMap")
    local origin7c = make_origin()
    local base_open7c = #opened
    last_doubao_opts = nil
    orch.transcribe_wav(wav_path, { local_only = true })
    support.wait(function()
      return last_doubao_opts ~= nil
    end, 1000)
    last_doubao_opts.on_final("用牛维姆写代码", { duration = 0.5 })
    support.wait(function()
      return #opened == base_open7c + 1
    end, 1500)
    local confirm7c = opened[#opened]
    ui_select_script = { 1, 3 } -- suggestion #1, then 拒绝该建议
    ui_select_step = 0
    vim.ui.select = function(items, opts, on_choice)
      ui_select_step = ui_select_step + 1
      on_choice(items[ui_select_script[ui_select_step]])
    end
    focus(confirm7c.handle)
    settle(30)
    keys("gs")
    support.wait(function()
      return #fake.memory_calls == 1
    end, 1000)
    support.eq(fake.memory_calls[1].argv, { "reject-suggestion" }, "reject uses reject-suggestion")
    support.eq(fake.memory_calls[1].payload.source, "牛维姆", "rejected source")
    support.eq(fake.memory_calls[1].payload.target, "Neovim", "rejected target")
    support.eq(confirm7c.handle.get_buf_text(), "用牛维姆写代码", "reject leaves text unchanged")
    vim.ui.select = saved_ui_select
    focus(confirm7c.handle)
    keys("q")

    -- Match-mode preview/batch commands pass argv and render structured output.
    fake.memory_calls = {}
    reset_echo()
    vim.cmd([[S2TMemory preview --source go --target Go --match-mode case_insensitive --text "please go"]])
    support.wait(function()
      return #fake.memory_calls == 1
    end, 1000)
    support.eq(fake.memory_calls[1].argv, {
      "preview", "--source", "go", "--target", "Go", "--match-mode", "case_insensitive",
      "--text", "please go",
    }, "S2TMemory preview argv")
    local preview_output = wait_echo("ptok-preview")
    support.truthy(preview_output:find("matched", 1, true) ~= nil, "preview output shows matched reason")
    support.truthy(preview_output:find("mode=case_insensitive", 1, true) ~= nil,
      "preview output shows requested mode")
    support.truthy(preview_output:find("需要预览令牌", 1, true) ~= nil,
      "preview output shows preview token requirement")

    fake.memory_calls = {}
    reset_echo()
    vim.cmd("S2TMemory mode-preview --ids r-1 --samples /tmp/samples.jsonl --details")
    support.wait(function()
      return #fake.memory_calls == 1
    end, 1000)
    support.eq(fake.memory_calls[1].argv, {
      "mode-preview", "--ids", "r-1", "--samples", "/tmp/samples.jsonl", "--details",
    }, "S2TMemory mode-preview argv")
    local manifest_output = wait_echo("模式清单")
    support.truthy(manifest_output:find("mode exact -> normalized", 1, true) ~= nil,
      "mode-preview lists mode change")
    support.truthy(manifest_output:find("short_word_kept_exact", 1, true) ~= nil,
      "mode-preview lists skipped reason")
    support.truthy(manifest_output:find("样本回放", 1, true) ~= nil,
      "mode-preview shows sample summary")

    fake.memory_calls = {}
    reset_echo()
    vim.cmd("S2TMemory mode-apply --manifest /tmp/manifest.json")
    support.wait(function()
      return #fake.memory_calls == 1
    end, 1000)
    support.eq(fake.memory_calls[1].argv, { "mode-apply", "--manifest", "/tmp/manifest.json" },
      "S2TMemory mode-apply argv")
    local apply_output = wait_echo("模式应用完成")
    support.truthy(apply_output:find("mode exact -> normalized", 1, true) ~= nil,
      "mode-apply output shows applied change")
    support.truthy(apply_output:find("反向清单", 1, true) ~= nil,
      "mode-apply output mentions reverse manifest")

    fake.memory_calls = {}
    reset_echo()
    vim.cmd("S2TMemory dictionary import --input /tmp/dict.json --format json --name demo --scope personal")
    support.wait(function()
      return #fake.memory_calls == 1
    end, 1000)
    local dict_preview_output = wait_echo("规则模式建议")
    support.truthy(dict_preview_output:find("github -> GitHub", 1, true) ~= nil,
      "dictionary preview shows rule suggestion")
    support.truthy(dict_preview_output:find("case_insensitive", 1, true) ~= nil,
      "dictionary preview shows recommended mode")

    -- Dictionary management commands pass argv through to the CLI.
    fake.reset()
    reset_echo()
    vim.cmd("S2TMemory dictionary list --scope personal")
    support.wait(function()
      return #fake.memory_calls == 1
    end, 1000)
    support.eq(fake.memory_calls[1].argv, { "dictionary", "list", "--scope", "personal" },
      "dictionary list argv")
    wait_echo("词库")
    fake.memory_calls = {}
    vim.cmd("S2TMemory dictionary import --input /tmp/nope.txt --format txt --name demo --scope project --source s --license MIT")
    local dict_err_output = wait_echo("project-id")
    support.eq(#fake.memory_calls, 0, "project scope without project-id rejected locally")
    support.truthy(dict_err_output:find("project", 1, true) ~= nil, "project-id error explained")

    -- Split-first-letter subcommands: local arg checks, formatting, restore JSON and apply confirm.
    fake.reset()
    fake.split_preview_applicable = true
    reset_echo()
    vim.cmd([[S2TMemory split-preview --id r-split --text "用 C max"]])
    support.wait(function() return #fake.memory_calls == 1 end, 1000)
    support.eq(fake.memory_calls[1].argv,
      { "split-preview", "--id", "r-split", "--text", "用 C max" }, "split-preview argv forwarded")
    local sp_out = wait_echo("stok-ui-3")
    support.truthy(sp_out:find("C max", 1, true) ~= nil and sp_out:find("applicable=true", 1, true) ~= nil,
      "split-preview output renders proposed source and applicability")

    local restore_desc = {
      rule_id = "r-split", expected_revision = 3, source = "Cmax",
      match_mode = "exact", target = "Demo Term",
    }
    fake.memory_calls = {}
    reset_echo()
    vim.cmd("S2TMemory split-preview --restore '" .. vim.json.encode(restore_desc) .. "'")
    support.wait(function() return #fake.memory_calls == 1 end, 1000)
    support.eq(fake.memory_calls[1].argv[1], "split-preview", "restore preview action")
    support.eq(fake.memory_calls[1].argv[2], "--restore", "restore flag forwarded")
    support.eq(vim.json.decode(fake.memory_calls[1].argv[3]).target, "Demo Term",
      "single-quoted --restore JSON with spaces survives split_command_args")

    fake.memory_calls = {}
    reset_echo()
    vim.cmd("S2TMemory split-apply --id r-split --expected-revision 2")
    support.eq(#fake.memory_calls, 0, "split-apply without --preview-token blocked locally")
    support.truthy(wait_echo("--preview-token"):find("--preview-token", 1, true) ~= nil,
      "missing preview-token explained")

    reset_echo()
    vim.cmd("S2TMemory split-apply --id r-split --expected-revision 2 --preview-token stok-ui-3")
    support.eq(#fake.memory_calls, 0, "declined interactive split-apply confirmation writes nothing")
    support.truthy(wait_echo("已取消"):find("已取消", 1, true) ~= nil, "cancel echoed")

    fake.memory_calls = {}
    reset_echo()
    vim.cmd("S2TMemory split-apply --id r-split --expected-revision 2 --preview-token stok-ui-3 --db-generation g-test --yes")
    support.wait(function() return #fake.memory_calls == 1 end, 1000)
    support.truthy(not vim.tbl_contains(fake.memory_calls[1].argv, "--yes"), "--yes is local-only and stripped")
    local sa_out = wait_echo("反向描述 JSON")
    support.truthy(sa_out:find("拆分变更已提交", 1, true) ~= nil, "split-apply output renders applied transition")
    local smod_for_cmd = require("s2t.memory.session")
    support.truthy(smod_for_cmd.split_reverse_for_rule("r-split") ~= nil,
      "CLI split-apply records reverse descriptor in session")

    -- No-arg split-restore picks from session reverses; explicit --restore opens directly.
    local split_mod_ui = require("s2t.ui.nui.memory_split_preview")
    local orig_ui_open = split_mod_ui.open
    local restore_opened = {}
    split_mod_ui.open = function(opts)
      local h = orig_ui_open(opts)
      restore_opened[#restore_opened + 1] = h
      return h
    end
    local saved_select = vim.ui.select
    vim.ui.select = function(items, _, cb) cb(items[1]) end
    reset_echo()
    vim.cmd("S2TMemory split-restore")
    vim.ui.select = saved_select
    support.eq(#restore_opened, 1, "no-arg split-restore opens session reverse picker without arg error")
    support.wait(function()
      return restore_opened[1] and not restore_opened[1]:get_state().loading
    end, 1000)
    restore_opened[1]:close()

    vim.cmd("S2TMemory split-restore --id r-split")
    support.eq(#restore_opened, 1, "split-restore rejects --id locally")
    smod_for_cmd.clear_session_candidates(nil)
    reset_echo()
    vim.cmd("S2TMemory split-restore")
    support.truthy(wait_echo("本会话暂无暂存的拆分反向描述"):find("本会话暂无", 1, true) ~= nil,
      "empty session reverse list explains manual --restore fallback")
    split_mod_ui.open = orig_ui_open

    -- Post-send learn split_suggestions are remembered as session split candidates
    -- even though the CLI excludes those edits from ordinary learning votes.
    support.configure({
      memory = {
        mode = "observe",
        data_dir = support.root .. "/memory-split-learn",
        timeout_ms = 800,
        learn_timeout_ms = 800,
      },
      output = { cmux = { enabled = false, dispatch_timeout_ms = 300 } },
    })
    fake.reset()
    fake.learn_result = {
      v = 1, duplicate = false, stale_generation = false, stale_event = false,
      candidates = 0, paused = 0, skipped = { split_linked_existing_rule = 2 },
      split_suggestions = {
        {
          rule_id = "r-split", expected_revision = 2, candidate_rule_ids = { "r-split" },
          source = "C max", proposed_source = "C max", rule_source = "Cmax", target = "DemoTerm",
          old_match_mode = "exact", proposed_match_mode = "normalized",
          reason = "confirmed_rule_split_match", applicable = true,
          before_bytes = { 4, 9 }, after_bytes = { 4, 12 }, segment = 0,
        },
        {
          candidate_rule_ids = { "r-a", "r-b" },
          source = "C max", proposed_source = "", rule_source = "", target = "DemoTerm",
          old_match_mode = "exact", proposed_match_mode = "normalized",
          reason = "ambiguous_rule", applicable = false,
          before_bytes = { 4, 9 }, after_bytes = { 4, 12 }, segment = 0,
        },
      },
    }
    local function switch_to_normal_window()
      vim.cmd("tabnew")
    end
    local saved_split_snapshot = target_mod.snapshot
    target_mod.snapshot = function() return nil end
    switch_to_normal_window()
    local smod = require("s2t.memory.session")
    smod.clear_session_candidates(nil)
    local _, split_learn_base = start_transcribe("用 C max")
    support.wait(function() return #opened > split_learn_base end, 1500)
    local learn_confirm = opened[#opened]
    focus(learn_confirm.handle)
    vim.api.nvim_buf_set_lines(learn_confirm.handle.bufnr, 0, -1, false, { "用 DemoTerm" })
    keys("<CR>")
    support.wait(function() return #fake.learn_calls == 1 end, 1500)
    local learn_pid = fake.learn_calls[1].payload.project_id
    support.wait(function()
      local list = smod.session_candidates(learn_pid)
      local count = 0
      for _, item in ipairs(list) do
        if item.kind == "split_learn" then count = count + 1 end
      end
      return count == 2
    end, 1000)
    local split_session_items = {}
    for _, item in ipairs(smod.session_candidates(learn_pid)) do
      if item.kind == "split_learn" then split_session_items[#split_session_items + 1] = item end
    end
    support.eq(#split_session_items, 2, "learn split_suggestions remembered in session store")
    support.truthy(split_session_items[1].split.applicable == true
      and split_session_items[1].split.rule_id == "r-split", "applicable split candidate keeps rule id")
    support.truthy(split_session_items[2].split.applicable == false
      and split_session_items[2].split.rule_id == nil
      and #split_session_items[2].split.candidate_rule_ids == 2,
      "ambiguous non-applicable split suggestion kept with candidate ids")
    smod.clear_session_candidates(nil)
    fake.learn_result = nil

    -- In-confirm hand-edit analyze split_suggestions flow: gr routes to
    -- split-preview/split-apply on the matched active rule, never confirm add.
    support.configure({
      memory = {
        mode = "active",
        data_dir = support.root .. "/memory-split-confirm",
        timeout_ms = 800,
        learn_timeout_ms = 800,
      },
      output = { cmux = { enabled = false, dispatch_timeout_ms = 300 } },
    })
    fake.reset()
    fake.split_rules = {
      { id = "r-split", source = "Cmax", target = "DemoTerm", state = "active",
        revision = 2, match_mode = "exact" },
    }
    fake.analyze_result = {
      v = 1, mode = "suggest", enhancement = "available",
      raw_changes = { { from = "", to = " ", before_bytes = { 5, 5 }, after_bytes = { 5, 6 } } },
      decisions = {
        { kind = "skip", change_ids = { 0 }, from = "", to = " ", reason = "non_term_replacement" },
      },
      split_suggestions = {
        {
          source = "C max", target = "DemoTerm", joined_source = "Cmax",
          proposed_source = "C max", reason = "split_first_letter",
          before_bytes = { 4, 9 }, after_bytes = { 4, 12 }, decision_index = 0,
        },
      },
    }
    local split_mod = require("s2t.ui.nui.memory_split_preview")
    local orig_split_open = split_mod.open
    local confirm_split_handles = {}
    split_mod.open = function(opts)
      local h = orig_split_open(opts)
      confirm_split_handles[#confirm_split_handles + 1] = h
      return h
    end
    switch_to_normal_window()
    local _, split_cf_base = start_transcribe("用 C max。")
    support.wait(function() return #opened > split_cf_base end, 1500)
    local cf_handle = opened[#opened].handle
    focus(cf_handle)
    vim.api.nvim_buf_set_lines(cf_handle.bufnr, 0, -1, false, { "用 DemoTerm。" })
    support.wait(function()
      local ctrl = cf_handle:get_controller()
      for _, item in ipairs(ctrl:get_candidates()) do
        if item.kind == "split_analyze" then return true end
      end
      return false
    end, 2000)
    local confirm_before_split = #fake.confirm_calls
    cf_handle:get_controller():request_preview()
    support.wait(function()
      return #confirm_split_handles == 1 and confirm_split_handles[1] ~= nil
        and not confirm_split_handles[1]:get_state().loading
        and confirm_split_handles[1]:get_state().preview ~= nil
    end, 1500)
    local cf_split_preview = assert(confirm_split_handles[1], "split preview window opened from gr")
    support.eq(cf_split_preview:get_state().preview.rule_id, "r-split",
      "gr resolved joined_source to active rule id")
    cf_split_preview:save()
    support.wait(function()
      for _, call in ipairs(fake.memory_calls) do
        if call.argv[1] == "split-apply" then return true end
      end
      return false
    end, 1500)
    local split_apply_call = nil
    for _, call in ipairs(fake.memory_calls) do
      if call.argv[1] == "split-apply" then split_apply_call = call end
    end
    support.truthy(split_apply_call ~= nil and vim.tbl_contains(split_apply_call.argv, "r-split")
      and vim.tbl_contains(split_apply_call.argv, "stok-ui-3"),
      "gr split preview save submits split-apply with preview token")
    support.eq(#fake.confirm_calls, confirm_before_split,
      "split candidate never falls back to confirm add/approve")
    smod.clear_session_candidates(nil)
    split_mod.open = orig_split_open
    target_mod.snapshot = saved_split_snapshot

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
  vim.api.nvim_echo = original_echo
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
  support.eq(init_res.schema_version, 6, "real init schema version")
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
  support.eq(observed.mode, "suggest", "real observe response reports CLI mode")
  support.eq(type(observed.suggestions), "table", "real observe response includes suggestions array")

  -- New integration features: --enhance, cli_mode off/protect, resources override.
  local ok_code, err_code = await(function(cb)
    client.memory(cfg, { "add", "--source", "科德X", "--target", "CodeX", "--state", "active" }, cb)
  end)
  support.truthy(ok_code, "real add CodeX rule: " .. tostring(err_code and err_code.code))
  local enhanced_cfg = vim.tbl_extend("force", cfg, { enhance = "unicode" })
  local ok_enh, err_enh, enhanced = await(function(cb)
    client.correct(enhanced_cfg, { text = "使用ＣｏｄｅＸ", observe = false }, cb)
  end)
  support.truthy(ok_enh, "real enhanced correct succeeded: " .. tostring(err_enh and err_enh.code))
  support.eq(enhanced.mode, "suggest", "enhanced response mode")
  support.eq(enhanced.enhancement, "available", "enhanced response enhancement")
  support.eq(#enhanced.suggestions, 1, "enhanced unicode suggestion returned")
  support.eq(enhanced.suggestions[1].source, "ＣｏｄｅＸ", "enhanced suggestion original source")
  support.eq(enhanced.suggestions[1].target, "CodeX", "enhanced suggestion target")
  support.eq(enhanced.suggestions[1].start, 6, "enhanced suggestion byte start")
  support.eq(enhanced.suggestions[1]["end"], 21, "enhanced suggestion byte end")
  local ok_base, err_base, base_res = await(function(cb)
    client.correct(cfg, { text = "使用ＣｏｄｅＸ", observe = false }, cb)
  end)
  support.truthy(ok_base, "real baseline correct succeeded: " .. tostring(err_base and err_base.code))
  support.eq(#base_res.suggestions, 0, "baseline without --enhance returns no fullwidth suggestion")

  local off_cfg = vim.tbl_extend("force", cfg, { cli_mode = "off" })
  local ok_off, err_off, off_res = await(function(cb)
    client.correct(off_cfg, { text = "用牛维姆打开", observe = false }, cb)
  end)
  support.truthy(ok_off, "real off cli_mode succeeded: " .. tostring(err_off and err_off.code))
  support.eq(off_res.mode, "off", "off response mode")
  support.eq(off_res.enhancement, "off", "off response enhancement")
  support.eq(off_res.text, "用Neovim打开", "off exact rules still apply")
  support.eq(#off_res.suggestions, 0, "off returns no suggestions")

  local ok_short, err_short = await(function(cb)
    client.memory(cfg, { "add", "--source", "麦克", "--target", "Mac", "--state", "active" }, cb)
  end)
  support.truthy(ok_short, "real add short manual rule: " .. tostring(err_short and err_short.code))
  local protect_cfg = vim.tbl_extend("force", cfg, { cli_mode = "protect" })
  local ok_protect, err_protect, protect_res = await(function(cb)
    client.correct(protect_cfg, { text = "升级麦克风系统", observe = false }, cb)
  end)
  support.truthy(ok_protect, "real protect correct succeeded: " .. tostring(err_protect and err_protect.code))
  support.eq(protect_res.mode, "protect", "protect response mode")
  support.eq(type(protect_res.warnings), "table", "protect response warnings table")
  support.eq(#protect_res.warnings, 1, "manual short rule risk warning returned")
  support.eq(protect_res.warnings[1].reason, "short_rule_inside_longer_word", "warning reason")
  support.eq(#protect_res.suggestions, 0, "protect returns no suggestions")

  local res_cfg = vim.tbl_extend("force", cfg, { resources_dir = support.root .. "/missing-resources" })
  local ok_res, err_res, res_missing = await(function(cb)
    client.correct(res_cfg, { text = "用牛维姆打开", observe = false }, cb)
  end)
  support.truthy(ok_res, "real missing resources fallback succeeded: " .. tostring(err_res and err_res.code))
  support.eq(res_missing.enhancement, "unavailable", "explicit missing resources reports unavailable")
  support.eq(res_missing.text, "用Neovim打开", "missing resources still applies exact rule")
  support.eq(#res_missing.suggestions, 0, "missing resources returns no suggestions")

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
  support.eq(type(learn_res.conflicts), "number", "real learn reports conflicts")
  support.eq(type(learn_res.feedback), "table", "real learn reports feedback")
  support.eq(type(learn_res.feedback.kept), "number", "real learn feedback has kept count")
  support.eq(learn_res.mode, "suggest", "real learn reports CLI mode")
  support.eq(type(learn_res.enhanced_candidates), "table", "real learn reports enhanced_candidates array")

  -- Local adapter project ids are not registered in the CLI project store;
  -- the adapter must omit them from experience so correct/learn still work.
  local unregistered_project = "prj-0000000000000001"
  local ok_proj, err_proj, proj_res = await(function(cb)
    client.correct(cfg, {
      text = "用牛维姆打开",
      observe = false,
      project_id = unregistered_project,
      document_terms = { { target = "Neovim" } },
      session_terms = { { source = "牛维姆", target = "Neovim", age_seconds = 10 } },
    }, cb)
  end)
  support.truthy(ok_proj, "real correct with unregistered local project id: "
    .. tostring(err_proj and err_proj.code))
  support.eq(proj_res.text, "用Neovim打开", "real correct applies rules without registered project")

  local proj_session = session_mod.new({
    utterance_id = "u-real-cli-project",
    event_id = "e-real-cli-project",
    created_at = session_mod.utc_now(),
    project_id = unregistered_project,
  })
  proj_session:on_correct_result({
    v = 1,
    text = "用克劳德扣打开",
    applied = {},
    db_generation = generation,
    not_ready = false,
  }, "observe")
  proj_session:set_before("用克劳德扣打开")
  local proj_payload = proj_session:finalize_payload("用Claude Code打开。")
  support.truthy(proj_payload ~= nil, "real project session built learn payload")
  local ok_learn_proj, err_learn_proj = await(function(cb)
    client.learn(cfg, proj_payload, cb)
  end, 4000)
  support.truthy(ok_learn_proj, "real learn with unregistered local project id: "
    .. tostring(err_learn_proj and err_learn_proj.code))

  local ok_policy, err_policy, policy = await(function(cb)
    client.memory(cfg, { "policy" }, cb)
  end)
  support.truthy(ok_policy, "real policy query succeeded: " .. tostring(err_policy and err_policy.code))
  support.eq(policy.policy.mode, "legacy", "real new database starts in legacy policy")
  support.eq(policy.policy.version, "dynamic-v2", "real policy version reported")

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

  local ok_grouped, err_grouped, grouped = await(function(cb)
    client.memory(cfg, { "review", "--group-by-term" }, cb)
  end)
  support.truthy(ok_grouped, "real grouped review succeeded: " .. tostring(err_grouped and err_grouped.code))
  support.eq(type(grouped.groups), "table", "real grouped review returns groups")
  local grouped_alias = nil
  for _, group in ipairs(grouped.groups or {}) do
    if group.target == "Claude Code" then
      for _, alias in ipairs(group.aliases or {}) do
        if alias.id == pending_rule.id then
          grouped_alias = alias
          break
        end
      end
    end
  end
  support.truthy(grouped_alias ~= nil, "real grouped review includes pending alias")

  local ok_approve, err_approve = await(function(cb)
    client.memory(cfg, { "approve", pending_rule.id }, cb)
  end)
  support.truthy(ok_approve, "real approve succeeded: " .. tostring(err_approve and err_approve.code))
  local ok_final, err_final, final_corrected = await(function(cb)
    client.correct(cfg, { text = "用克劳德扣打开", observe = false }, cb)
  end)
  support.truthy(ok_final, "real final correct succeeded: " .. tostring(err_final and err_final.code))
  support.eq(final_corrected.text, "用Claude Code打开", "real approved rule applies after process restart")

  local hotwords_path = support.root .. "/memory-hotwords.txt"
  local ok_hot, err_hot, hot = await(function(cb)
    client.memory(cfg, { "export-hotwords", "--output", hotwords_path }, cb)
  end)
  support.truthy(ok_hot, "real export-hotwords succeeded: " .. tostring(err_hot and err_hot.code))
  support.eq(hot.path, hotwords_path, "real export-hotwords path returned")
  support.truthy(type(hot.terms) == "number" and hot.terms >= 1,
    "real export-hotwords exported active terms")
  local hot_content = support.read_file(hotwords_path)
  support.truthy(hot_content and hot_content:find("Claude Code", 1, true) ~= nil,
    "real export-hotwords contains approved target")

  local ok_batch_add, err_batch_add, batch_added = await(function(cb)
    client.memory(cfg, {
      "add",
      "--source",
      "临时词",
      "--target",
      "TempTerm",
      "--state",
      "pending",
    }, cb)
  end)
  support.truthy(ok_batch_add, "real batch fixture added: " .. tostring(err_batch_add and err_batch_add.code))
  local batch_rule = batch_added.rule
  local ok_batch, err_batch, batch_res = await(function(cb)
    client.memory(cfg, { "approve-batch" }, {
      v = 1,
      confirm_conflict = false,
      items = { { id = batch_rule.id, expected_revision = batch_rule.revision } },
    }, cb)
  end)
  support.truthy(ok_batch, "real approve-batch succeeded: " .. tostring(err_batch and err_batch.code))
  support.eq(batch_res.approved[1].id, batch_rule.id, "real approve-batch approved selected rule")
  support.eq(batch_res.approved[1].state, "active", "real approve-batch activates rule")

  -- Atomic confirm: success, stale generation, stale related revision, conflict.
  local ok_pending, err_pending, pending_added = await(function(cb)
    client.memory(cfg, {
      "add",
      "--source",
      "确认源",
      "--target",
      "ConfirmTarget",
      "--state",
      "pending",
    }, cb)
  end)
  support.truthy(ok_pending, "real confirm fixture added: " .. tostring(err_pending and err_pending.code))
  local pending_rule = pending_added.rule
  local ok_confirm, err_confirm, confirmed = await(function(cb)
    client.confirm(cfg, {
      v = 1,
      db_generation = generation,
      action = "approve",
      rule_id = pending_rule.id,
      expected_revision = pending_rule.revision,
      expected_source = pending_rule.source,
      expected_target = pending_rule.target,
    }, cb)
  end)
  support.truthy(ok_confirm, "real atomic confirm succeeded: " .. tostring(err_confirm and err_confirm.code))
  support.eq(confirmed.rule.state, "active", "real atomic confirm activates rule")
  support.eq(confirmed.rule.revision, pending_rule.revision + 1, "real atomic confirm increments revision")

  local ok_stale_gen, err_stale_gen = await(function(cb)
    client.confirm(cfg, {
      v = 1,
      db_generation = "stale-generation",
      action = "add",
      source = "不应写入",
      target = "NeverTarget",
      state = "active",
    }, cb)
  end)
  support.eq(ok_stale_gen, false, "real confirm stale generation rejected")
  support.eq(err_stale_gen.code, "stale_generation", "real confirm stale generation code")

  local ok_stale_rel, err_stale_rel = await(function(cb)
    client.confirm(cfg, {
      v = 1,
      db_generation = generation,
      action = "add",
      source = "不应写入",
      target = "NeverTarget",
      state = "active",
      related_rules = { { id = pending_rule.id, revision = 99 } },
    }, cb)
  end)
  support.eq(ok_stale_rel, false, "real confirm stale related revision rejected")
  support.eq(err_stale_rel.code, "stale_suggestion", "real confirm stale related code")

  local ok_conflict, err_conflict = await(function(cb)
    client.confirm(cfg, {
      v = 1,
      db_generation = generation,
      action = "add",
      source = "牛维姆",
      target = "OtherTarget",
      state = "active",
    }, cb)
  end)
  support.eq(ok_conflict, false, "real confirm active conflict rejected")
  support.eq(err_conflict.code, "conflict", "real confirm conflict code")

  -- New adapter features against the real binary: format, caller context
  -- (document/session terms), and the dictionary management roundtrip.
  local ok_fmt, err_fmt, formatted = await(function(cb)
    client.format(cfg, { text = "用Neovim写代码" }, cb)
  end)
  support.truthy(ok_fmt, "real format succeeded: " .. tostring(err_fmt and err_fmt.code))
  support.eq(formatted.status, "ok", "real format status ok")
  support.eq(formatted.text, "用 Neovim 写代码", "real format inserts CJK/latin spaces")
  support.eq(#formatted.edits, 2, "real format returns both edits")

  local ok_doc, err_doc, doc_res = await(function(cb)
    client.correct(cfg, {
      text = "打开维艾斯科德走兰途看看",
      observe = true,
      document_terms = { { target = "VS Code", alias = "维艾斯科德" } },
      session_terms = { { source = "兰途", target = "BlueMap", age_seconds = 5 } },
    }, cb)
  end)
  support.truthy(ok_doc, "real correct with caller context succeeded: " .. tostring(err_doc and err_doc.code))
  local doc_suggestion = nil
  local session_suggestion = nil
  for _, item in ipairs(doc_res.suggestions or {}) do
    if item.source == "维艾斯科德" then
      doc_suggestion = item
    elseif item.source == "兰途" then
      session_suggestion = item
    end
  end
  support.truthy(doc_suggestion ~= nil and doc_suggestion.target == "VS Code",
    "document term yields a read-only suggestion")
  support.truthy(session_suggestion ~= nil and session_suggestion.target == "BlueMap",
    "session term yields a read-only suggestion")
  support.eq(doc_res.text, "打开维艾斯科德走兰途看看", "caller context never changes observe text")

  local dict_path = support.root .. "/dict.json"
  support.write_file(dict_path, vim.json.encode({
    kind = "s2t-memory-dictionary",
    format_version = 1,
    source = "tests",
    license = "MIT",
    terms = {
      { target = "RustRover", aliases = { "拉斯特罗弗" }, source_type = "user" },
      { target = "Neovim", aliases = vim.NIL, source_type = "user" },
    },
  }))
  local dict_argv = { "dictionary", "import", "--input", dict_path, "--format", "json",
    "--name", "adapter-dict", "--scope", "personal" }
  local ok_dprev, err_dprev, dprev = await(function(cb)
    client.memory(cfg, dict_argv, cb)
  end)
  support.truthy(ok_dprev, "real dictionary preview succeeded: " .. tostring(err_dprev and err_dprev.code))
  support.eq(dprev.applied, false, "dictionary import preview is read-only")
  support.truthy(type(dprev.preview_token) == "string" and dprev.preview_token ~= "",
    "dictionary preview returns a token")
  local apply_argv = vim.deepcopy(dict_argv)
  table.insert(apply_argv, "--apply")
  table.insert(apply_argv, "--preview-token")
  table.insert(apply_argv, dprev.preview_token)
  local ok_dapp, err_dapp, dapp = await(function(cb)
    client.memory(cfg, apply_argv, cb)
  end)
  support.truthy(ok_dapp, "real dictionary apply succeeded: " .. tostring(err_dapp and err_dapp.code))
  support.eq(dapp.name, "adapter-dict", "applied dictionary name")
  support.eq(dapp.version, 1, "first dictionary version")

  local ok_dlist, err_dlist, dlist = await(function(cb)
    client.memory(cfg, { "dictionary", "list", "--scope", "personal" }, cb)
  end)
  support.truthy(ok_dlist, "real dictionary list succeeded: " .. tostring(err_dlist and err_dlist.code))
  local listed = nil
  for _, item in ipairs(dlist.dictionaries or {}) do
    if item.name == "adapter-dict" then
      listed = item
    end
  end
  support.truthy(listed ~= nil and listed.enabled, "dictionary listed and enabled")
  local dict_revision = listed and listed.revision or nil

  local ok_ddict, err_ddict, dict_correct = await(function(cb)
    client.correct(cfg, { text = "打开拉斯特罗弗", observe = true }, cb)
  end)
  support.truthy(ok_ddict, "real correct with dictionary succeeded: " .. tostring(err_ddict and err_ddict.code))
  local dict_suggestion = nil
  for _, item in ipairs(dict_correct.suggestions or {}) do
    if item.target == "RustRover" then
      dict_suggestion = item
    end
  end
  support.truthy(dict_suggestion ~= nil and dict_suggestion.origin_kind == "dictionary",
    "enabled dictionary yields read-only dictionary suggestion")

  local ok_ddel, err_ddel = await(function(cb)
    client.memory(cfg, { "dictionary", "delete", "--name", "adapter-dict",
      "--scope", "personal", "--expected-revision", tostring(dict_revision), "--yes" }, cb)
  end)
  support.truthy(ok_ddel, "real dictionary delete succeeded: " .. tostring(err_ddel and err_ddel.code))

  -- Schema 6 match modes through the real CLI adapter.
  local ok_mode_add, err_mode_add, mode_added = await(function(cb)
    client.memory(cfg, {
      "add", "--source", "Open Code", "--target", "Opencode",
      "--state", "active", "--match-mode", "normalized",
    }, cb)
  end)
  support.truthy(ok_mode_add, "real add normalized rule succeeded: "
    .. tostring(err_mode_add and err_mode_add.code))
  support.eq(mode_added.rule.match_mode, "normalized", "real add returns normalized match_mode")
  local ok_mode_correct, err_mode_correct, mode_corrected = await(function(cb)
    client.correct(cfg, { text = "用OPEN-CODE和open  code写", observe = false }, cb)
  end)
  support.truthy(ok_mode_correct, "real normalized correct succeeded: "
    .. tostring(err_mode_correct and err_mode_correct.code))
  support.eq(mode_corrected.text, "用Opencode和Opencode写", "real normalized rule covers variants")
  support.eq(#mode_corrected.applied, 2, "real normalized returns both applied refs")
  support.eq(mode_corrected.applied[1].from, "OPEN-CODE", "applied.from is actual matched variant")
  support.eq(mode_corrected.applied[2].from, "open  code", "applied keeps second variant")

  local ok_preview, err_preview, preview = await(function(cb)
    client.memory(cfg, {
      "preview", "--source", "Open Code", "--target", "Opencode",
      "--match-mode", "normalized", "--text", "用OPEN-CODE写",
    }, cb)
  end)
  support.truthy(ok_preview, "real preview succeeded: " .. tostring(err_preview and err_preview.code))
  support.eq(preview.preview.simulated, false, "real preview uses supplied text")
  support.eq(preview.preview.baseline.applied[1].from, "OPEN-CODE",
    "real preview baseline shows real hit")
  support.eq(preview.preview.recommended_match_mode, "normalized", "real preview recommendation")

  local ok_list_mode, err_list_mode, listed_mode = await(function(cb)
    client.memory(cfg, { "list", "--state", "active" }, cb)
  end)
  support.truthy(ok_list_mode, "real list with match modes succeeded: "
    .. tostring(err_list_mode and err_list_mode.code))
  local open_rule = nil
  for _, rule in ipairs(listed_mode.rules or {}) do
    if rule.source == "Open Code" and rule.target == "Opencode" then
      open_rule = rule
    end
  end
  support.truthy(open_rule ~= nil, "real list includes normalized rule")
  support.eq(open_rule.match_mode, "normalized", "real list reports match_mode")
  support.truthy(type(open_rule.recommended_match_mode) == "string", "real list includes recommendation")
  support.eq(type(open_rule.conflicts), "table", "real list includes conflicts array")

  local ok_chatgpt, err_chatgpt, chatgpt_added = await(function(cb)
    client.memory(cfg, {
      "add", "--source", "chatgpt", "--target", "ChatGPT", "--state", "pending",
    }, cb)
  end)
  support.truthy(ok_chatgpt, "real pending chatgpt rule added: "
    .. tostring(err_chatgpt and err_chatgpt.code))
  local ok_batch_mode, err_batch_mode, batch_mode = await(function(cb)
    client.memory(cfg, { "approve-batch" }, {
      v = 1,
      confirm_conflict = false,
      items = {
        {
          id = chatgpt_added.rule.id,
          expected_revision = chatgpt_added.rule.revision,
          match_mode = "case_insensitive",
        },
      },
    }, cb)
  end)
  support.truthy(ok_batch_mode, "real approve-batch with match_mode succeeded: "
    .. tostring(err_batch_mode and err_batch_mode.code))
  support.eq(batch_mode.approved[1].match_mode, "case_insensitive",
    "real approve-batch applies requested match_mode")
  local ok_chatgpt_correct, err_chatgpt_correct, chatgpt_corrected = await(function(cb)
    client.correct(cfg, { text = "打开 CHATGPT", observe = false }, cb)
  end)
  support.truthy(ok_chatgpt_correct, "real case-insensitive correct succeeded: "
    .. tostring(err_chatgpt_correct and err_chatgpt_correct.code))
  support.eq(chatgpt_corrected.text, "打开 ChatGPT", "real case-insensitive rule applies")

  local ok_us_add, err_us_add, us_added = await(function(cb)
    client.memory(cfg, {
      "add", "--source", "us", "--target", "Us", "--state", "pending",
    }, cb)
  end)
  support.truthy(ok_us_add, "real pending short rule added: " .. tostring(err_us_add and err_us_add.code))
  local ok_us_preview, err_us_preview, us_preview = await(function(cb)
    client.memory(cfg, {
      "preview", "--source", "us", "--target", "Us",
      "--match-mode", "normalized", "--text", "us", "--rule-id", us_added.rule.id,
    }, cb)
  end)
  support.truthy(ok_us_preview, "real short preview succeeded: "
    .. tostring(err_us_preview and err_us_preview.code))
  support.eq(us_preview.preview.preview_required, true, "real short preview requires token")
  support.truthy(type(us_preview.preview.preview_token) == "string",
    "real short preview returns bound token")
  local ok_us_approve, err_us_approve, us_approved = await(function(cb)
    client.memory(cfg, { "approve-batch" }, {
      v = 1,
      confirm_conflict = false,
      items = {
        {
          id = us_added.rule.id,
          expected_revision = us_added.rule.revision,
          match_mode = "normalized",
          preview_token = us_preview.preview.preview_token,
        },
      },
    }, cb)
  end)
  support.truthy(ok_us_approve, "real short rule approve with token succeeded: "
    .. tostring(err_us_approve and err_us_approve.code))
  support.eq(us_approved.approved[1].match_mode, "normalized", "real short rule mode applied")

  local ok_git_add, err_git_add, git_added = await(function(cb)
    client.memory(cfg, {
      "add", "--source", "Git Hub", "--target", "GitHub", "--state", "active",
    }, cb)
  end)
  support.truthy(ok_git_add, "real exact Git Hub rule added: "
    .. tostring(err_git_add and err_git_add.code))
  local ok_mp, err_mp, mp = await(function(cb)
    client.memory(cfg, { "mode-preview", "--ids", git_added.rule.id }, cb)
  end)
  support.truthy(ok_mp, "real mode-preview succeeded: " .. tostring(err_mp and err_mp.code))
  support.eq(mp.manifest.entries[1].old_mode, "exact", "real mode-preview old mode")
  support.eq(mp.manifest.entries[1].new_mode, "normalized", "real mode-preview new mode")
  local manifest_path = support.root .. "/mode-manifest.json"
  support.write_file(manifest_path, vim.json.encode(mp.manifest))
  local ok_ma, err_ma, ma = await(function(cb)
    client.memory(cfg, { "mode-apply", "--manifest", manifest_path }, cb)
  end)
  support.truthy(ok_ma, "real mode-apply succeeded: " .. tostring(err_ma and err_ma.code))
  support.eq(ma.applied[1].new_mode, "normalized", "real mode-apply changed mode")
  local reverse_path = support.root .. "/mode-reverse.json"
  support.write_file(reverse_path, vim.json.encode(ma.reverse_manifest))
  local ok_mr, err_mr, mr = await(function(cb)
    client.memory(cfg, { "mode-apply", "--manifest", reverse_path }, cb)
  end)
  support.truthy(ok_mr, "real reverse mode-apply succeeded: " .. tostring(err_mr and err_mr.code))
  support.eq(mr.applied[1].new_mode, "exact", "real reverse manifest restores exact")

  support.truthy(type(dprev.rule_suggestions) == "table" and #dprev.rule_suggestions >= 1,
    "real dictionary preview returns rule_suggestions")
  local dict_rule_suggestion = nil
  for _, item in ipairs(dprev.rule_suggestions or {}) do
    if item.source == "拉斯特罗弗" and item.target == "RustRover" then
      dict_rule_suggestion = item
    end
  end
  support.truthy(dict_rule_suggestion ~= nil, "real dictionary preview suggests alias rule")
  support.truthy(type(dict_rule_suggestion.recommended_match_mode) == "string",
    "real dictionary rule suggestion carries mode")

  -- ASR first-letter split expansion / confirmation / restore roundtrip on real CLI.
  local ok_cadd, err_cadd, cadd = await(function(cb)
    client.memory(cfg, {
      "add", "--source", "Cmax", "--target", "DemoTerm", "--state", "active",
    }, cb)
  end)
  support.truthy(ok_cadd, "real add Cmax rule succeeded: " .. tostring(err_cadd and err_cadd.code))
  local split_rule_id = cadd.rule.id

  local ok_sa, err_sa, sa = await(function(cb)
    client.analyze(cfg, {
      before = "用 C max。", after = "用 DemoTerm。", applied = {},
    }, cb)
  end)
  support.truthy(ok_sa, "real split analyze succeeded: " .. tostring(err_sa and err_sa.code))
  support.truthy(type(sa.split_suggestions) == "table" and #sa.split_suggestions >= 1,
    "real analyze returns split_suggestions for C max -> DemoTerm")
  support.eq(sa.split_suggestions[1].joined_source, "Cmax", "real analyze joined_source")

  local now_rfc = os.date("!%Y-%m-%dT%H:%M:%SZ")
  local ok_sl, err_sl, sl = await(function(cb)
    client.learn(cfg, {
      v = 1, event_id = "evt-split-real-1", utterance_id = "utt-split-real-1",
      created_at = now_rfc, db_generation = generation,
      segments = { { stage = "asr", before = "用 C max。", after = "用 DemoTerm。", applied = {} } },
    }, cb)
  end)
  support.truthy(ok_sl, "real split learn succeeded: " .. tostring(err_sl and err_sl.code))
  support.truthy(type(sl.split_suggestions) == "table", "real learn returns split_suggestions")
  local linked_learn_split = nil
  for _, item in ipairs(sl.split_suggestions or {}) do
    if item.rule_id == split_rule_id then linked_learn_split = item end
  end
  support.truthy(linked_learn_split and linked_learn_split.applicable == true
    and type(linked_learn_split.expected_revision) == "number",
    "learn links confirmed Cmax rule with expected_revision and applicable=true")

  local ok_sp, err_sp, sp = await(function(cb)
    client.memory(cfg, { "split-preview", "--id", split_rule_id, "--text", "用 C max" }, cb)
  end)
  support.truthy(ok_sp, "real split-preview succeeded: " .. tostring(err_sp and err_sp.code))
  support.eq(sp.preview.applicable, true, "real split-preview applicable")
  support.eq(sp.preview.proposed_rule.source, "C max", "real split-preview proposed source")
  support.eq(sp.preview.proposed_rule.match_mode, "normalized", "real split-preview proposed mode")

  local ok_no_tok, err_no_tok = await(function(cb)
    client.memory(cfg, {
      "split-apply", "--id", split_rule_id,
      "--expected-revision", tostring(sp.preview.expected_revision),
    }, cb)
  end)
  support.eq(ok_no_tok, false, "real split-apply without token rejected")
  support.eq(err_no_tok and err_no_tok.code, "preview_required", "real missing token error code")

  local ok_apply, err_apply, applied_split = await(function(cb)
    client.memory(cfg, {
      "split-apply", "--id", split_rule_id,
      "--expected-revision", tostring(sp.preview.expected_revision),
      "--preview-token", sp.preview.preview_token,
      "--db-generation", sp.preview.db_generation,
    }, cb)
  end)
  support.truthy(ok_apply, "real split-apply succeeded: " .. tostring(err_apply and err_apply.code))
  support.eq(applied_split.rule.source, "C max", "split-apply expands rule source")
  support.eq(applied_split.rule.match_mode, "normalized", "split-apply switches rule to normalized")
  support.truthy(type(applied_split.reverse) == "table", "split-apply returns reverse descriptor")

  local ok_exp_correct, err_exp_correct, exp_corrected = await(function(cb)
    client.correct(cfg, { text = "用 C Max 测试", observe = false }, cb)
  end)
  support.truthy(ok_exp_correct, "post-split correct succeeded: " .. tostring(err_exp_correct and err_exp_correct.code))
  support.truthy(exp_corrected.text:find("DemoTerm", 1, true) ~= nil,
    "expanded normalized rule corrects split variant")

  local desc_json = vim.json.encode(applied_split.reverse)
  local ok_rp, err_rp, rp = await(function(cb)
    client.memory(cfg, { "split-preview", "--restore", desc_json }, cb)
  end)
  support.truthy(ok_rp, "real restore split-preview succeeded: " .. tostring(err_rp and err_rp.code))
  support.eq(rp.preview.operation, "restore", "restore preview operation")
  support.eq(rp.preview.proposed_rule.source, "Cmax", "restore preview restores original source")

  local ok_rapply, err_rapply, rapply = await(function(cb)
    client.memory(cfg, {
      "split-apply", "--restore", desc_json,
      "--preview-token", rp.preview.preview_token,
    }, cb)
  end)
  support.truthy(ok_rapply, "real restore split-apply succeeded: " .. tostring(err_rapply and err_rapply.code))
  support.eq(rapply.rule.source, "Cmax", "restore returns original joined source")
  support.eq(rapply.rule.match_mode, "exact", "restore returns original match mode")
  support.truthy(rapply.rule.revision > applied_split.rule.revision,
    "restore advances revision instead of rewinding")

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
