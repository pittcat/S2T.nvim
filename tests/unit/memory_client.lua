local support = dofile("tests/support.lua")

local function await(fn, timeout)
  local done, ok, err, response = false, nil, nil, nil
  fn(function(a, b, c)
    done = true
    ok, err, response = a, b, c
  end)
  support.wait(function()
    return done
  end, timeout or 2000)
  return ok, err, response
end

local function make_split_preview(overrides)
  local preview = {
    rule_id = "r-split",
    operation = "expand",
    db_generation = "g-split",
    expected_revision = 2,
    baseline_rule = { source = "Cmax", target = "DemoTerm", match_mode = "exact" },
    proposed_rule = { source = "C max", target = "DemoTerm", match_mode = "normalized" },
    coverage_examples = { "C max", "c-max" },
    not_covered_examples = { "C maximum" },
    simulated = false,
    sample_text = "用 C max",
    baseline = { text = "用 C max", applied = {}, diagnostics = {} },
    proposed = { text = "用 DemoTerm", applied = {}, diagnostics = {} },
    old_form_preserved = true,
    conflicts = {},
    blockers = {},
    applicable = true,
    preview_required = true,
    preview_token = "stok-split-2",
  }
  for k, v in pairs(overrides or {}) do
    preview[k] = v
  end
  return { v = 1, ok = true, preview = preview }
end

local function main()
  support.configure({ memory = { mode = "off" } })
  local cfg = require("s2t.config").get()
  support.truthy(cfg.memory and cfg.memory.mode == "off", "memory defaults off")
  support.truthy(cfg.memory.data_dir ~= cfg.paths.history_file, "memory data dir independent of history")
  support.truthy(cfg.memory.timeout_ms == 100, "correct timeout default 100ms")
  support.eq(cfg.memory.enhance, "", "enhance defaults to empty baseline")
  support.eq(cfg.memory.cli_mode, "suggest", "CLI request mode defaults to suggest")
  support.eq(cfg.memory.resources_dir, "", "resources dir defaults to embedded lexicon")

  local schema = require("s2t.config.schema")
  local bad = vim.tbl_deep_extend("force", vim.deepcopy(cfg), {
    memory = { mode = "always", bin = "", timeout_ms = 0, highlight = "yes" },
  })
  local errors = schema.validate_config(bad)
  local joined = table.concat(errors, "\n")
  support.truthy(joined:find("memory.mode", 1, true), "invalid mode rejected")
  support.truthy(joined:find("memory.bin", 1, true), "empty bin rejected")
  support.truthy(joined:find("memory.timeout_ms", 1, true), "non-positive timeout rejected")
  support.truthy(joined:find("memory.highlight", 1, true), "non-boolean highlight rejected")
  local bad_enhance_type = vim.tbl_deep_extend("force", vim.deepcopy(cfg), { memory = { enhance = 123 } })
  local enhance_errors = table.concat(schema.validate_config(bad_enhance_type), "\n")
  support.truthy(enhance_errors:find("memory.enhance", 1, true), "non-string enhance rejected")
  local bad_enhance_token = vim.tbl_deep_extend("force", vim.deepcopy(cfg), { memory = { enhance = "unicode,bogus" } })
  support.truthy(table.concat(schema.validate_config(bad_enhance_token), "\n"):find("memory.enhance", 1, true),
    "unknown enhance option rejected")
  local bad_enhance_empty = vim.tbl_deep_extend("force", vim.deepcopy(cfg), { memory = { enhance = "unicode,,spelling" } })
  support.truthy(table.concat(schema.validate_config(bad_enhance_empty), "\n"):find("memory.enhance", 1, true),
    "empty enhance option rejected")
  local good_enhance = vim.tbl_deep_extend("force", vim.deepcopy(cfg), { memory = { enhance = "unicode, pinyin,spelling" } })
  support.eq(#schema.validate_config(good_enhance), 0, "valid enhance list accepted")
  local bad_cli_mode = vim.tbl_deep_extend("force", vim.deepcopy(cfg), { memory = { cli_mode = "always" } })
  support.truthy(table.concat(schema.validate_config(bad_cli_mode), "\n"):find("memory.cli_mode", 1, true),
    "invalid cli_mode rejected")
  local bad_resources = vim.tbl_deep_extend("force", vim.deepcopy(cfg), { memory = { resources_dir = 42 } })
  support.truthy(table.concat(schema.validate_config(bad_resources), "\n"):find("memory.resources_dir", 1, true),
    "non-string resources_dir rejected")
  local good_new_fields = vim.tbl_deep_extend("force", vim.deepcopy(cfg), {
    memory = { cli_mode = "protect", resources_dir = "/tmp/resources" },
  })
  support.eq(#schema.validate_config(good_new_fields), 0, "valid cli_mode/resources_dir accepted")

  -- Session: active applied refs survive only matching displayed ranges.
  local session_mod = require("s2t.memory.session")
  local s = session_mod.new({
    utterance_id = "u-session-1",
    event_id = "e-session-1",
    created_at = "2026-12-20T02:00:00Z",
  })
  local ref = {
    occurrence_id = "occ-1",
    rule_id = "r-1",
    revision = 2,
    from = "牛维姆",
    to = "Neovim",
    source_bytes = { 3, 12 },
    display_bytes = { 3, 9 },
  }
  s:on_correct_result({
    v = 1,
    text = "用Neovim打开",
    applied = { ref },
    db_generation = "g-01",
    not_ready = false,
  }, "active")
  s:set_before("用Neovim打开")
  support.eq(#s:get_current_applied(), 1, "matching display range keeps applied ref")
  s:on_polish("请用Neovim打开")
  support.eq(s.current_stage, "polish_1", "polish advances stage")
  s:set_before("请使用Neovim打开")
  local payload = s:finalize_payload("请使用Neovim打开")
  support.truthy(payload ~= nil, "terminal success builds learn payload")
  support.eq(payload.v, 1, "payload protocol version")
  support.eq(payload.event_id, "e-session-1", "payload event id")
  support.eq(payload.utterance_id, "u-session-1", "payload utterance id")
  support.eq(payload.created_at, "2026-12-20T02:00:00Z", "payload created_at")
  support.eq(payload.db_generation, "g-01", "payload generation")
  support.eq(#payload.segments, 2, "asr plus polish stage")
  support.eq(payload.segments[1].stage, "asr", "first stage name")
  support.eq(payload.segments[1].before, "用Neovim打开", "asr before")
  support.eq(payload.segments[1].after, "请用Neovim打开", "asr after")
  support.eq(#payload.segments[1].applied, 1, "asr keeps applied ref")
  support.eq(payload.segments[2].stage, "polish_1", "second stage name")
  support.eq(payload.segments[2].before, "请使用Neovim打开", "polish before")
  support.eq(payload.segments[2].after, "请使用Neovim打开", "polish after")
  support.eq(#payload.segments[2].applied, 0, "polish has no applied ref")
  support.truthy(s:is_submitted(), "session becomes submitted")
  support.eq(s:finalize_payload("again"), nil, "second terminal success is ignored")

  -- UI whitespace rewrite invalidates applied refs.
  local stale = session_mod.new({ utterance_id = "u-2", event_id = "e-2" })
  stale:on_correct_result({
    v = 1,
    text = "用Neovim打开",
    applied = { ref },
    db_generation = "g-02",
    not_ready = false,
  }, "active")
  stale:set_before("用 Neovim打开")
  support.eq(#stale:get_current_applied(), 0, "stale display range drops applied feedback")

  -- Observe mode ignores and never persists applied refs.
  local observed = session_mod.new({ utterance_id = "u-3", event_id = "e-3" })
  observed:on_correct_result({
    v = 1,
    text = "用牛维姆打开",
    applied = { ref },
    db_generation = "g-03",
    not_ready = false,
  }, "observe")
  observed:set_before("用牛维姆打开")
  support.eq(#observed:get_current_applied(), 0, "observe ignores applied refs")
  observed:on_polish("用牛维姆打开")
  support.eq(observed:finalize_recorded_payload(), nil, "no net change submits nothing")

  -- Not ready / failure / no changes never submit.
  local not_ready = session_mod.new({ utterance_id = "u-4", event_id = "e-4" })
  not_ready:on_correct_result({ not_ready = true, db_generation = vim.NIL, applied = {} }, "active")
  not_ready:set_before("a")
  support.eq(not_ready:finalize_payload("b"), nil, "not_ready never learns")
  local failed = session_mod.new({ utterance_id = "u-5", event_id = "e-5" })
  failed:on_correct_failure()
  failed:set_before("a")
  support.eq(failed:finalize_payload("b"), nil, "correct failure never learns")
  local unchanged = session_mod.new({ utterance_id = "u-6", event_id = "e-6" })
  unchanged:on_correct_result({
    v = 1,
    text = "a",
    applied = {},
    db_generation = "g-06",
    not_ready = false,
  }, "active")
  unchanged:set_before("a")
  support.eq(unchanged:finalize_payload("a"), nil, "unchanged confirm submits nothing")
  local discarded = session_mod.new({ utterance_id = "u-7", event_id = "e-7" })
  discarded:on_correct_result({
    v = 1,
    text = "a",
    applied = {},
    db_generation = "g-07",
    not_ready = false,
  }, "active")
  discarded:set_before("a")
  discarded:discard()
  support.eq(discarded:finalize_payload("b"), nil, "discarded session never learns")
  support.eq(#discarded.segments, 0, "discard clears body snapshots")

  -- Recorded-only terminal (local polish applied programmatically) excludes model stage.
  local local_polish = session_mod.new({ utterance_id = "u-8", event_id = "e-8" })
  local_polish:on_correct_result({
    v = 1,
    text = "a",
    applied = {},
    db_generation = "g-08",
    not_ready = false,
  }, "active")
  local_polish:set_before("a")
  local_polish:on_polish("b")
  local local_payload = local_polish:finalize_recorded_payload()
  support.truthy(local_payload ~= nil, "recorded stage still learns")
  support.eq(#local_payload.segments, 1, "model result is not a human segment")
  support.eq(local_payload.segments[1].stage, "asr", "recorded asr only")
  support.eq(local_payload.segments[1].after, "b", "recorded after value")

  -- Client protocol validation and timeout with a fake vim.system.
  local client = require("s2t.memory.client")
  local original_system = vim.system
  local command_seen, stdin_seen, killed = nil, nil, false
  local mode = "ok"
  local late_callback = nil
  vim.system = function(command, opts, on_exit)
    command_seen = vim.deepcopy(command)
    stdin_seen = opts and opts.stdin
    local obj = {
      kill = function()
        killed = true
      end,
    }
    if mode == "ok" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            text = "用牛维姆",
            applied = {},
            db_generation = "g-fake",
            not_ready = false,
          }),
          stderr = "",
        })
      end)
    elseif mode == "ok_with_fields" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            mode = "suggest",
            enhancement = "available",
            text = "用牛维姆",
            applied = {},
            db_generation = "g-fake",
            not_ready = false,
            suggestions = {
              {
                start = 3,
                ["end"] = 12,
                source = "牛维姆",
                target = "Neovim",
                matched_form = "牛维姆",
                matched_kind = "alias",
                support = "technical",
                reasons = { "unicode_width_fold_equivalent" },
                score = 0.9,
              },
            },
            warnings = {
              { rule_id = "r-1", revision = 1, source_bytes = { 3, 12 }, reason = "short_rule_inside_longer_word" },
            },
            interceptions = {
              { rule_id = "r-2", revision = 2, source_bytes = { 3, 12 }, reason = "short_rule_inside_longer_word" },
            },
          }),
          stderr = "",
        })
      end)
    elseif mode == "invalid_suggestion" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            text = "用牛维姆",
            applied = {},
            db_generation = "g-fake",
            not_ready = false,
            suggestions = {
              {
                start = 3,
                ["end"] = 12,
                source = "不匹配",
                target = "Neovim",
                matched_form = "牛维姆",
                matched_kind = "alias",
                support = "technical",
                reasons = {},
                score = 0.9,
              },
            },
          }),
          stderr = "",
        })
      end)
    elseif mode == "invalid_warning" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            text = "用牛维姆",
            applied = {},
            db_generation = "g-fake",
            not_ready = false,
            warnings = { { rule_id = "r-1", revision = 1, source_bytes = { 3, 99 }, reason = "" } },
          }),
          stderr = "",
        })
      end)
    elseif mode == "invalid_mode_field" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            mode = "weird",
            text = "用牛维姆",
            applied = {},
            db_generation = "g-fake",
            not_ready = false,
          }),
          stderr = "",
        })
      end)
    elseif mode == "invalid_observe" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            text = "changed",
            applied = {},
            db_generation = "g-fake",
            not_ready = false,
          }),
          stderr = "",
        })
      end)
    elseif mode == "timeout" then
      late_callback = on_exit
    elseif mode == "error_json" then
      vim.schedule(function()
        on_exit({ code = 2, stdout = '{"v":1,"error":{"code":"db_corrupt"}}', stderr = "db_corrupt" })
      end)
    elseif mode == "version" then
      vim.schedule(function()
        on_exit({ code = 0, stdout = '{"v":2,"text":"x","applied":[],"db_generation":null,"not_ready":true}', stderr = "" })
      end)
    elseif mode == "init_new_schema" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            ok = true,
            protocol_version = 1,
            schema_version = 7,
            db_generation = "g-fake",
          }),
          stderr = "",
        })
      end)
    elseif mode == "init_schema_2" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            ok = true,
            protocol_version = 1,
            schema_version = 2,
            db_generation = "g-fake",
          }),
          stderr = "",
        })
      end)
    elseif mode:match("^init_schema_[3456]$") then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            ok = true,
            protocol_version = 1,
            schema_version = tonumber(mode:sub(-1)),
            db_generation = "g-fake",
          }),
          stderr = "",
        })
      end)
    elseif mode == "learn_ok" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            duplicate = false,
            stale_generation = false,
            stale_event = false,
            candidates = 1,
            paused = 0,
            conflicts = 1,
            feedback = { kept = 1, reverted = 1, competing = 0, unknown = 0 },
            skipped = {},
          }),
          stderr = "",
        })
      end)
    elseif mode == "learn_with_fields" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            mode = "suggest",
            enhancement = "available",
            duplicate = false,
            stale_generation = false,
            stale_event = false,
            candidates = 1,
            paused = 0,
            conflicts = 0,
            feedback = { kept = 0, reverted = 0, competing = 0, unknown = 0 },
            skipped = {},
            enhanced_candidates = {
              { source = "VS 科德", target = "VS Code", reason = "term_like", occurrences = 2 },
            },
          }),
          stderr = "",
        })
      end)
    elseif mode == "learn_invalid_enhanced" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            duplicate = false,
            stale_generation = false,
            stale_event = false,
            candidates = 0,
            paused = 0,
            conflicts = 0,
            feedback = { kept = 0, reverted = 0, competing = 0, unknown = 0 },
            skipped = {},
            enhanced_candidates = {
              { source = "VS 科德", target = "VS Code", reason = "", occurrences = 0 },
            },
          }),
          stderr = "",
        })
      end)
    elseif mode == "learn_legacy" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            duplicate = false,
            stale_generation = false,
            stale_event = false,
            candidates = 0,
            paused = 0,
            skipped = {},
          }),
          stderr = "",
        })
      end)
    elseif mode == "learn_invalid_feedback" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            duplicate = false,
            stale_generation = false,
            stale_event = false,
            candidates = 0,
            paused = 0,
            conflicts = 0,
            feedback = { kept = "bad", reverted = 0, competing = 0, unknown = 0 },
            skipped = {},
          }),
          stderr = "",
        })
      end)
    elseif mode == "confirm_ok" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            ok = true,
            rule = { id = "r-9", source = "兰途", target = "BlueMap", state = "active", revision = 2 },
          }),
          stderr = "",
        })
      end)
    elseif mode == "confirm_invalid" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({ v = 1, ok = true }),
          stderr = "",
        })
      end)
    elseif mode == "memory_ok" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            ok = true,
            approved = {
              { id = "r-1", state = "active", revision = 3 },
            },
          }),
          stderr = "",
        })
      end)
    elseif mode == "learn_rule_suggestions_ok" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            duplicate = false,
            stale_generation = false,
            stale_event = false,
            candidates = 0,
            paused = 0,
            conflicts = 0,
            feedback = { kept = 0, reverted = 0, competing = 0, unknown = 0 },
            skipped = {},
            rule_suggestions = {
              {
                source = "Open Code",
                target = "Opencode",
                recommended_match_mode = "normalized",
                matched_match_mode = "normalized",
                reason = "explicit_multi_word_boundary",
                before_bytes = { 6, 15 },
                after_bytes = { 6, 14 },
                segment = 0,
              },
            },
          }),
          stderr = "",
        })
      end)
    elseif mode == "learn_rule_suggestions_invalid" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            duplicate = false,
            stale_generation = false,
            stale_event = false,
            candidates = 0,
            paused = 0,
            conflicts = 0,
            feedback = { kept = 0, reverted = 0, competing = 0, unknown = 0 },
            skipped = {},
            rule_suggestions = {
              {
                source = "Open Code",
                target = "Opencode",
                recommended_match_mode = "bogus",
                matched_match_mode = "normalized",
                reason = "explicit_multi_word_boundary",
                before_bytes = { 6, 15 },
                after_bytes = { 6, 14 },
                segment = 0,
              },
            },
          }),
          stderr = "",
        })
      end)
    elseif mode == "learn_split_ok" or mode == "learn_split_invalid" then
      local splits
      if mode == "learn_split_ok" then
        splits = {
          {
            rule_id = "r-split", expected_revision = 2,
            candidate_rule_ids = { "r-split" },
            source = "C max", proposed_source = "C max", rule_source = "Cmax",
            target = "DemoTerm", old_match_mode = "exact", proposed_match_mode = "normalized",
            reason = "confirmed_rule_split_match", applicable = true,
            before_bytes = { 4, 9 }, after_bytes = { 4, 12 }, segment = 0,
          },
          {
            candidate_rule_ids = { "r-a", "r-b" },
            source = "C max", proposed_source = "", rule_source = "",
            target = "DemoTerm", old_match_mode = "exact", proposed_match_mode = "normalized",
            reason = "ambiguous_rule", applicable = false,
            before_bytes = { 4, 9 }, after_bytes = { 4, 12 }, segment = 0,
          },
        }
      else
        splits = {
          {
            candidate_rule_ids = { "r-split" },
            source = "C max", proposed_source = "C max", rule_source = "Cmax",
            target = "DemoTerm", old_match_mode = "exact", proposed_match_mode = "normalized",
            reason = "confirmed_rule_split_match", applicable = true,
            before_bytes = { 4, 9 }, after_bytes = { 4, 12 }, segment = 0,
          },
        }
      end
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1, duplicate = false, stale_generation = false, stale_event = false,
            candidates = 0, paused = 0, skipped = { split_linked_existing_rule = 1 },
            split_suggestions = splits,
          }),
          stderr = "",
        })
      end)
    elseif mode == "analyze_split_ok" or mode == "analyze_split_invalid" then
      local item = {
        source = "C max", target = "DemoTerm", joined_source = "Cmax",
        proposed_source = "C max", reason = "split_first_letter",
        before_bytes = { 4, 9 }, after_bytes = { 4, 12 }, decision_index = 0,
      }
      if mode == "analyze_split_invalid" then
        item.joined_source = ""
      end
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1, mode = "suggest", enhancement = "available",
            raw_changes = { { from = "", to = " ", before_bytes = { 5, 5 }, after_bytes = { 5, 6 } } },
            decisions = {
              { kind = "skip", change_ids = { 0 }, from = "", to = " ",
                reason = "non_term_replacement" },
            },
            split_suggestions = { item },
          }),
          stderr = "",
        })
      end)
    elseif mode == "split_preview_ok" then
      vim.schedule(function()
        on_exit({ code = 0, stdout = vim.json.encode(make_split_preview()), stderr = "" })
      end)
    elseif mode == "split_preview_blocked" then
      vim.schedule(function()
        on_exit({ code = 0, stdout = vim.json.encode(make_split_preview({
          applicable = false,
          preview_token = vim.NIL,
          blockers = { { code = "conflict", rule_id = "r-other", existing_target = "Other" } },
        })), stderr = "" })
      end)
    elseif mode == "split_preview_invalid" then
      local body = make_split_preview({ applicable = true })
      body.preview.preview_token = nil
      vim.schedule(function()
        on_exit({ code = 0, stdout = vim.json.encode(body), stderr = "" })
      end)
    elseif mode == "split_preview_bad_op" then
      vim.schedule(function()
        on_exit({ code = 0, stdout = vim.json.encode(make_split_preview({
          operation = "bogus",
        })), stderr = "" })
      end)
    elseif mode == "split_apply_ok" or mode == "split_apply_invalid" then
      local descriptor = {
        rule_id = "r-split", expected_revision = 3, source = "Cmax",
        match_mode = "exact", target = "DemoTerm",
      }
      if mode == "split_apply_invalid" then
        descriptor.expected_revision = 0
      end
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1, ok = true,
            rule = { id = "r-split", source = "C max", target = "DemoTerm",
              state = "active", revision = 3, match_mode = "normalized" },
            previous_source = "Cmax", previous_match_mode = "exact",
            previous_revision = 2, db_generation = "g-split",
            reverse = descriptor,
          }),
          stderr = "",
        })
      end)
    elseif mode == "rules_ok" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            ok = true,
            rules = {
              {
                id = "r-1", state = "active", revision = 2, source = "Open Code", target = "Opencode",
                match_mode = "normalized", recommended_match_mode = "normalized",
                recommendation_reason = "explicit_multi_word_boundary",
                coverage_examples = { "OPEN CODE", "Open-Code" },
                not_covered_examples = { "protected_spans" },
                conflicts = {
                  {
                    rule_id = "r-2", source = "Open Code", target = "Other", state = "pending",
                    revision = 1, match_mode = "exact",
                  },
                },
              },
            },
          }),
          stderr = "",
        })
      end)
    elseif mode == "rules_invalid" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            ok = true,
            rules = {
              { id = "r-1", state = "active", revision = 2, source = "Open Code", target = "Opencode", match_mode = "bogus" },
            },
          }),
          stderr = "",
        })
      end)
    elseif mode == "preview_ok" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            ok = true,
            preview = {
              source = "go", target = "Go", match_mode = "case_insensitive",
              db_generation = "g-fake", recommended_match_mode = "exact",
              recommendation_reason = "short_ascii_word",
              recommendation_risk = "short_ascii_word_may_change_natural_language",
              coverage_examples = { "go" }, not_covered_examples = { "GO" },
              simulated = false, sample_text = "please go",
              baseline = { text = "please go", applied = {}, diagnostics = {} },
              proposed = {
                text = "please Go",
                applied = {
                  {
                    occurrence_id = "occ-preview-rule-7-9", rule_id = "preview-rule", revision = 1,
                    from = "go", to = "Go", source_bytes = { 7, 9 }, display_bytes = { 7, 9 },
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
              preview_token = "ptok-fake",
            },
          }),
          stderr = "",
        })
      end)
    elseif mode == "preview_invalid" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            ok = true,
            preview = { source = "go", target = "Go", match_mode = "bogus" },
          }),
          stderr = "",
        })
      end)
    elseif mode == "manifest_ok" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            ok = true,
            manifest = {
              v = 1,
              kind = "s2t-memory-mode-manifest",
              db_generation = "g-fake",
              exported_at = "2026-12-22T02:00:00Z",
              entries = {
                {
                  rule_id = "r-1", expected_revision = 1, source = "Open Code", target = "Opencode",
                  old_mode = "exact", new_mode = "normalized", recommended_mode = "normalized",
                  recommendation_reason = "explicit_multi_word_boundary", conflicts = {},
                  selected = true,
                },
              },
              skipped = {
                {
                  rule_id = "r-short", reason = "short_word_kept_exact",
                  match_mode = "exact", recommended_mode = "exact",
                },
              },
              samples = {
                samples = 1, changed_sentences = 1, baseline_hits = 0, proposed_hits = 1,
                new_hits = 1, ambiguous_candidates = 0, protected_candidates = 0,
                boundary_rejected_candidates = 0, annotated_samples = 1,
                sentence_accuracy_before = 0, sentence_accuracy_after = 1,
                before_correct_after_wrong_lines = {},
              },
            },
          }),
          stderr = "",
        })
      end)
    elseif mode == "manifest_invalid" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            ok = true,
            manifest = {
              v = 1, kind = "s2t-memory-mode-manifest", db_generation = "g-fake",
              exported_at = "2026-12-22T02:00:00Z",
              entries = {
                {
                  rule_id = "r-1", expected_revision = 1, source = "Open Code", target = "Opencode",
                  old_mode = "bogus", new_mode = "normalized", recommended_mode = "normalized",
                  recommendation_reason = "explicit_multi_word_boundary", conflicts = {}, selected = true,
                },
              },
              skipped = {},
            },
          }),
          stderr = "",
        })
      end)
    elseif mode == "apply_ok" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            ok = true,
            applied = {
              {
                rule_id = "r-1", old_mode = "exact", new_mode = "normalized",
                previous_revision = 1, new_revision = 2,
              },
            },
            reverse_manifest = {
              v = 1, kind = "s2t-memory-mode-manifest", db_generation = "g-fake",
              exported_at = "2026-12-22T02:00:00Z",
              entries = {
                {
                  rule_id = "r-1", expected_revision = 2, source = "Open Code", target = "Opencode",
                  old_mode = "normalized", new_mode = "exact", recommended_mode = "normalized",
                  recommendation_reason = "explicit_multi_word_boundary", conflicts = {}, selected = true,
                },
              },
              skipped = {},
            },
          }),
          stderr = "",
        })
      end)
    elseif mode == "apply_invalid" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            ok = true,
            applied = {
              {
                rule_id = "r-1", old_mode = "exact", new_mode = "bogus",
                previous_revision = 1, new_revision = 2,
              },
            },
          }),
          stderr = "",
        })
      end)
    elseif mode == "dictionary_preview_ok" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            ok = true,
            applied = false,
            rule_suggestions = {
              {
                source = "github", target = "GitHub", recommended_match_mode = "case_insensitive",
                reason = "case_normalization", source_origin = "lowercase_standard_term",
                coverage_examples = { "github", "GitHub" }, not_covered_examples = {},
                confirmation_required = true, note = "read-only",
              },
            },
          }),
          stderr = "",
        })
      end)
    elseif mode == "dictionary_preview_invalid" then
      vim.schedule(function()
        on_exit({
          code = 0,
          stdout = vim.json.encode({
            v = 1,
            ok = true,
            applied = false,
            rule_suggestions = {
              {
                source = "github", target = "GitHub", recommended_match_mode = "bogus",
                reason = "case_normalization", source_origin = "lowercase_standard_term",
                confirmation_required = true,
              },
            },
          }),
          stderr = "",
        })
      end)
    end
    return obj
  end

  local fake_cfg = { bin = "s2t-memory", data_dir = "/tmp/s2t memory test", timeout_ms = 50 }
  local ok, err, res = await(function(cb)
    client.correct(fake_cfg, { text = "用牛维姆", observe = true }, cb)
  end)
  support.truthy(ok, "valid correct response accepted")
  support.eq(res.db_generation, "g-fake", "db generation returned")
  support.eq(command_seen[1], "s2t-memory", "bin passed as argv[1] without shell")
  support.eq(command_seen[2], "--data-dir", "data dir global flag")
  support.eq(command_seen[3], "/tmp/s2t memory test", "data dir path single argv element")
  support.eq(command_seen[4], "correct", "subcommand argv")
  support.eq(#command_seen, 4, "no --enhance/--resources-dir flags when unset")
  support.eq(vim.json.decode(stdin_seen).observe, true, "observe flag in stdin JSON")
  support.eq(vim.json.decode(stdin_seen).mode, "suggest", "CLI mode sent in stdin JSON")

  fake_cfg.cli_mode = "protect"
  ok, err, res = await(function(cb)
    client.correct(fake_cfg, { text = "用牛维姆", observe = false }, cb)
  end)
  support.truthy(ok, "protect mode correct accepted")
  support.eq(vim.json.decode(stdin_seen).mode, "protect", "cli_mode values forwarded")
  fake_cfg.cli_mode = "suggest"

  fake_cfg.resources_dir = "/tmp/s2t resources test"
  ok, err, res = await(function(cb)
    client.correct(fake_cfg, { text = "用牛维姆", observe = false }, cb)
  end)
  support.truthy(ok, "correct with resources_dir accepted")
  support.eq(command_seen[4], "--resources-dir", "resources override global flag")
  support.eq(command_seen[5], "/tmp/s2t resources test", "resources path single argv")
  support.eq(command_seen[6], "correct", "correct after global flags")
  fake_cfg.resources_dir = ""

  fake_cfg.enhance = " unicode, pinyin,spelling "
  ok, err, res = await(function(cb)
    client.correct(fake_cfg, { text = "用牛维姆", observe = false }, cb)
  end)
  support.truthy(ok, "correct with enhance accepted")
  support.eq(command_seen[4], "correct", "enhanced correct still uses correct subcommand")
  support.eq(command_seen[5], "--enhance", "enhance flag passed as argv")
  support.eq(command_seen[6], "unicode,pinyin,spelling", "enhance list normalized into single argv")
  fake_cfg.enhance = ""

  mode = "invalid_observe"
  ok, err = await(function(cb)
    client.correct(fake_cfg, { text = "用牛维姆", observe = true }, cb)
  end)
  support.eq(ok, false, "observe text change is an invalid response")
  support.eq(err.code, "invalid_response", "invalid observe error code")

  mode = "ok_with_fields"
  ok, err, res = await(function(cb)
    client.correct(fake_cfg, { text = "用牛维姆", observe = true }, cb)
  end)
  support.truthy(ok, "mode/enhancement/suggestions/warnings/interceptions accepted")
  support.eq(res.mode, "suggest", "response mode surfaced")
  support.eq(res.enhancement, "available", "enhancement surfaced")
  support.eq(res.suggestions[1].target, "Neovim", "suggestion parsed")
  support.eq(res.warnings[1].reason, "short_rule_inside_longer_word", "warning reason parsed")
  support.eq(res.interceptions[1].rule_id, "r-2", "interception rule parsed")

  mode = "invalid_suggestion"
  ok, err = await(function(cb)
    client.correct(fake_cfg, { text = "用牛维姆", observe = true }, cb)
  end)
  support.eq(ok, false, "suggestion source/range mismatch rejected")
  support.eq(err.code, "invalid_response", "bad suggestion invalid_response")

  mode = "invalid_warning"
  ok, err = await(function(cb)
    client.correct(fake_cfg, { text = "用牛维姆", observe = true }, cb)
  end)
  support.eq(ok, false, "malformed warning rejected")
  support.eq(err.code, "invalid_response", "bad warning invalid_response")

  mode = "invalid_mode_field"
  ok, err = await(function(cb)
    client.correct(fake_cfg, { text = "用牛维姆", observe = true }, cb)
  end)
  support.eq(ok, false, "invalid response mode rejected")
  support.eq(err.code, "invalid_response", "bad mode invalid_response")

  mode = "timeout"
  killed = false
  local timeout_cb_count = 0
  local timeout_ok, timeout_err = nil, nil
  client.correct({ bin = "s2t-memory", data_dir = "/tmp/x", timeout_ms = 5 }, {
    text = "用牛维姆",
    observe = false,
  }, function(a, b)
    timeout_cb_count = timeout_cb_count + 1
    timeout_ok, timeout_err = a, b
  end)
  support.wait(function()
    return timeout_cb_count == 1
  end, 1000)
  support.eq(timeout_ok, false, "timeout fails")
  support.eq(timeout_err.code, "timeout", "timeout code")
  support.truthy(killed, "timeout kills child")
  support.truthy(late_callback ~= nil, "late callback retained")
  late_callback({ code = 0, stdout = '{"v":1,"text":"x","applied":[],"db_generation":"g","not_ready":false}', stderr = "" })
  vim.wait(20, function()
    return false
  end)
  support.eq(timeout_cb_count, 1, "late callback after timeout is ignored")

  mode = "error_json"
  ok, err = await(function(cb)
    client.correct(fake_cfg, { text = "x", observe = false }, cb)
  end)
  support.eq(ok, false, "nonzero exit fails")
  support.eq(err.code, "db_corrupt", "CLI error code surfaced")

  mode = "version"
  ok, err = await(function(cb)
    client.correct(fake_cfg, { text = "x", observe = false }, cb)
  end)
  support.eq(ok, false, "protocol version mismatch fails")
  support.eq(err.code, "version_mismatch", "version mismatch code")

  mode = "init_new_schema"
  ok, err = await(function(cb)
    client.init({ bin = "s2t-memory", data_dir = "/tmp/x", manage_timeout_ms = 50 }, cb)
  end)
  support.eq(ok, false, "new schema handshake fails")
  support.eq(err.code, "schema_too_new", "schema too new code")

  mode = "init_schema_2"
  ok, err, res = await(function(cb)
    client.init({ bin = "s2t-memory", data_dir = "/tmp/x", manage_timeout_ms = 50 }, cb)
  end)
  support.eq(ok, true, "schema 2 handshake accepted")
  support.eq(res.schema_version, 2, "schema 2 version returned")

  for _, schema in ipairs({ 3, 4, 5, 6 }) do
    mode = "init_schema_" .. schema
    ok, err, res = await(function(cb)
      client.init({ bin = "s2t-memory", data_dir = "/tmp/x", manage_timeout_ms = 50 }, cb)
    end)
    support.eq(ok, true, mode .. " handshake accepted")
    support.eq(res.schema_version, schema, mode .. " version returned")
  end

  mode = "learn_ok"
  ok, err, res = await(function(cb)
    client.learn(fake_cfg, { v = 1 }, cb)
  end)
  support.eq(ok, true, "schema 3 learn response accepted")
  support.eq(res.conflicts, 1, "learn conflicts returned")
  support.eq(res.feedback.reverted, 1, "learn feedback returned")

  support.eq(vim.json.decode(stdin_seen).mode, "suggest", "learn request forwards cli_mode")

  mode = "learn_with_fields"
  ok, err, res = await(function(cb)
    client.learn(fake_cfg, { v = 1 }, cb)
  end)
  support.eq(ok, true, "learn response with mode/enhanced_candidates accepted")
  support.eq(res.enhanced_candidates[1].target, "VS Code", "enhanced candidate parsed")

  mode = "learn_invalid_enhanced"
  ok, err = await(function(cb)
    client.learn(fake_cfg, { v = 1 }, cb)
  end)
  support.eq(ok, false, "malformed enhanced candidate rejected")
  support.eq(err.code, "invalid_response", "bad enhanced candidate code")

  mode = "learn_legacy"
  ok, err = await(function(cb)
    client.learn(fake_cfg, { v = 1 }, cb)
  end)
  support.eq(ok, true, "schema 2 learn response without feedback accepted")

  mode = "learn_invalid_feedback"
  ok, err = await(function(cb)
    client.learn(fake_cfg, { v = 1 }, cb)
  end)
  support.eq(ok, false, "malformed learn feedback rejected")
  support.eq(err.code, "invalid_response", "malformed learn feedback code")

  mode = "confirm_ok"
  stdin_seen = nil
  ok, err, res = await(function(cb)
    client.confirm(fake_cfg, {
      v = 1,
      db_generation = "g-fake",
      action = "add",
      source = "兰途",
      target = "BlueMap",
      state = "active",
    }, cb)
  end)
  support.eq(ok, true, "confirm response accepted")
  support.eq(res.rule.id, "r-9", "confirm rule returned")
  support.eq(command_seen[4], "memory", "confirm uses memory subcommand")
  support.eq(command_seen[5], "confirm", "confirm action argv")
  support.eq(vim.json.decode(stdin_seen).action, "add", "confirm payload action")

  mode = "confirm_invalid"
  ok, err = await(function(cb)
    client.confirm(fake_cfg, { v = 1, db_generation = "g-fake", action = "add", source = "a", target = "b" }, cb)
  end)
  support.eq(ok, false, "confirm without rule rejected")
  support.eq(err.code, "invalid_response", "bad confirm invalid_response")

  mode = "memory_ok"
  stdin_seen = nil
  ok, err, res = await(function(cb)
    client.memory(fake_cfg, { "approve-batch", "--confirm-conflict" }, {
      v = 1,
      confirm_conflict = true,
      items = { { id = "r-1", expected_revision = 2 } },
    }, cb)
  end)
  support.eq(ok, true, "memory stdin request accepted")
  support.eq(res.approved[1].id, "r-1", "approve-batch response returned")
  support.eq(command_seen[4], "memory", "memory subcommand argv")
  support.eq(command_seen[5], "approve-batch", "memory action argv")
  support.eq(command_seen[6], "--confirm-conflict", "memory flag argv")
  local memory_stdin = vim.json.decode(stdin_seen)
  support.eq(memory_stdin.v, 1, "memory stdin protocol version")
  support.eq(memory_stdin.confirm_conflict, true, "memory stdin confirm flag")
  support.eq(memory_stdin.items[1].id, "r-1", "memory stdin item id")
  support.eq(memory_stdin.items[1].expected_revision, 2, "memory stdin item revision")

  mode = "learn_rule_suggestions_ok"
  ok, err, res = await(function(cb)
    client.learn(fake_cfg, { v = 1 }, cb)
  end)
  support.eq(ok, true, "schema 6 learn rule_suggestions accepted")
  support.eq(res.rule_suggestions[1].recommended_match_mode, "normalized", "rule suggestion parsed")

  mode = "learn_rule_suggestions_invalid"
  ok, err = await(function(cb)
    client.learn(fake_cfg, { v = 1 }, cb)
  end)
  support.eq(ok, false, "malformed rule suggestion rejected")
  support.eq(err.code, "invalid_response", "bad rule suggestion code")

  mode = "rules_ok"
  ok, err, res = await(function(cb)
    client.memory(fake_cfg, { "list" }, cb)
  end)
  support.eq(ok, true, "schema 6 rule list fields accepted")
  support.eq(res.rules[1].match_mode, "normalized", "rule match_mode parsed")
  support.eq(res.rules[1].conflicts[1].rule_id, "r-2", "rule conflict parsed")

  mode = "rules_invalid"
  ok, err = await(function(cb)
    client.memory(fake_cfg, { "list" }, cb)
  end)
  support.eq(ok, false, "invalid match_mode rejected")
  support.eq(err.code, "invalid_response", "bad match_mode code")

  mode = "preview_ok"
  ok, err, res = await(function(cb)
    client.memory(fake_cfg, {
      "preview", "--source", "go", "--target", "Go", "--match-mode", "case_insensitive",
      "--text", "please go",
    }, cb)
  end)
  support.eq(ok, true, "preview response accepted")
  support.eq(res.preview.preview_token, "ptok-fake", "preview token returned")
  support.eq(res.preview.proposed.diagnostics[1].reason, "matched", "preview diagnostic parsed")

  mode = "preview_invalid"
  ok, err = await(function(cb)
    client.memory(fake_cfg, { "preview", "--source", "go", "--target", "Go" }, cb)
  end)
  support.eq(ok, false, "malformed preview rejected")
  support.eq(err.code, "invalid_response", "bad preview code")

  mode = "manifest_ok"
  ok, err, res = await(function(cb)
    client.memory(fake_cfg, { "mode-preview", "--ids", "r-1" }, cb)
  end)
  support.eq(ok, true, "mode-preview manifest accepted")
  support.eq(res.manifest.entries[1].new_mode, "normalized", "manifest entry parsed")
  support.eq(res.manifest.skipped[1].reason, "short_word_kept_exact", "manifest skipped parsed")

  mode = "manifest_invalid"
  ok, err = await(function(cb)
    client.memory(fake_cfg, { "mode-preview", "--ids", "r-1" }, cb)
  end)
  support.eq(ok, false, "malformed manifest rejected")
  support.eq(err.code, "invalid_response", "bad manifest code")

  mode = "apply_ok"
  ok, err, res = await(function(cb)
    client.memory(fake_cfg, { "mode-apply", "--manifest", "/tmp/m.json" }, cb)
  end)
  support.eq(ok, true, "mode-apply response accepted")
  support.eq(res.applied[1].new_mode, "normalized", "applied mode parsed")
  support.eq(res.reverse_manifest.entries[1].new_mode, "exact", "reverse manifest parsed")

  mode = "apply_invalid"
  ok, err = await(function(cb)
    client.memory(fake_cfg, { "mode-apply", "--manifest", "/tmp/m.json" }, cb)
  end)
  support.eq(ok, false, "malformed mode-apply response rejected")
  support.eq(err.code, "invalid_response", "bad mode-apply code")

  mode = "dictionary_preview_ok"
  ok, err, res = await(function(cb)
    client.memory(fake_cfg, {
      "dictionary", "import", "--input", "/tmp/d.json", "--format", "json",
      "--name", "demo", "--scope", "personal",
    }, cb)
  end)
  support.eq(ok, true, "dictionary preview rule_suggestions accepted")
  support.eq(res.rule_suggestions[1].recommended_match_mode, "case_insensitive",
    "dictionary rule suggestion parsed")

  mode = "dictionary_preview_invalid"
  ok, err = await(function(cb)
    client.memory(fake_cfg, {
      "dictionary", "import", "--input", "/tmp/d.json", "--format", "json",
      "--name", "demo", "--scope", "personal",
    }, cb)
  end)
  support.eq(ok, false, "malformed dictionary rule_suggestion rejected")
  support.eq(err.code, "invalid_response", "bad dictionary rule suggestion code")

  mode = "learn_split_ok"
  ok, err, res = await(function(cb)
    client.learn(fake_cfg, { v = 1 }, cb)
  end)
  support.eq(ok, true, "learn split_suggestions with ambiguous entry accepted")
  support.eq(#res.split_suggestions, 2, "two learn split suggestions parsed")
  support.eq(res.split_suggestions[1].rule_id, "r-split", "linked split rule_id parsed")
  support.eq(res.split_suggestions[2].rule_id, nil, "ambiguous split rule_id omitted")
  support.eq(res.split_suggestions[2].proposed_source, "", "ambiguous empty proposed_source allowed")

  mode = "learn_split_invalid"
  ok, err = await(function(cb)
    client.learn(fake_cfg, { v = 1 }, cb)
  end)
  support.eq(ok, false, "applicable split suggestion without rule_id rejected")
  support.eq(err.code, "invalid_response", "bad learn split code")

  mode = "analyze_split_ok"
  ok, err, res = await(function(cb)
    client.analyze(fake_cfg, { before = "用 C max。", after = "用 DemoTerm。", applied = {} }, cb)
  end)
  support.eq(ok, true, "analyze split_suggestions accepted")
  support.eq(res.split_suggestions[1].joined_source, "Cmax", "analyze joined_source parsed")

  mode = "analyze_split_invalid"
  ok, err = await(function(cb)
    client.analyze(fake_cfg, { before = "用 C max。", after = "用 DemoTerm。", applied = {} }, cb)
  end)
  support.eq(ok, false, "analyze split suggestion with empty joined_source rejected")
  support.eq(err.code, "invalid_response", "bad analyze split code")

  mode = "split_preview_ok"
  ok, err, res = await(function(cb)
    client.memory(fake_cfg, { "split-preview", "--id", "r-split" }, cb)
  end)
  support.eq(ok, true, "split-preview response accepted")
  support.eq(res.preview.proposed_rule.source, "C max", "split-preview proposed source parsed")

  mode = "split_preview_blocked"
  ok, err, res = await(function(cb)
    client.memory(fake_cfg, { "split-preview", "--id", "r-split" }, cb)
  end)
  support.eq(ok, true, "applicable=false split-preview with blockers accepted")
  support.eq(res.preview.applicable, false, "blocked preview applicable false")
  support.eq(res.preview.blockers[1].code, "conflict", "blocker code parsed")

  mode = "split_preview_invalid"
  ok, err = await(function(cb)
    client.memory(fake_cfg, { "split-preview", "--id", "r-split" }, cb)
  end)
  support.eq(ok, false, "applicable split-preview without token rejected")
  support.eq(err.code, "invalid_response", "missing split token code")

  mode = "split_preview_bad_op"
  ok, err = await(function(cb)
    client.memory(fake_cfg, { "split-preview", "--id", "r-split" }, cb)
  end)
  support.eq(ok, false, "unknown split operation rejected")

  mode = "split_apply_ok"
  ok, err, res = await(function(cb)
    client.memory(fake_cfg, { "split-apply", "--id", "r-split", "--expected-revision", "2",
      "--preview-token", "stok-split-2" }, cb)
  end)
  support.eq(ok, true, "split-apply response accepted")
  support.eq(res.reverse.source, "Cmax", "split-apply reverse descriptor parsed")

  mode = "split_apply_invalid"
  ok, err = await(function(cb)
    client.memory(fake_cfg, { "split-apply", "--id", "r-split", "--expected-revision", "2",
      "--preview-token", "stok-split-2" }, cb)
  end)
  support.eq(ok, false, "split-apply with invalid reverse revision rejected")

  support.truthy(client.valid_split_descriptor({
    rule_id = "r-split", expected_revision = 3, source = "Cmax",
    match_mode = "exact", target = "DemoTerm",
  }), "valid split descriptor helper accepts canonical descriptor")
  support.eq(client.valid_split_descriptor({
    rule_id = "r-split", expected_revision = 3, source = "",
    match_mode = "exact", target = "DemoTerm",
  }), false, "valid split descriptor rejects empty source")

  -- Session transient split candidates and in-memory reverse descriptors.
  local smod = require("s2t.memory.session")
  smod.clear_session_candidates(nil)
  local added = smod.remember_candidates("prj-split-unit", {
    { source = "C max", target = "DemoTerm", kind = "suggestion", reason = "term_like" },
    { source = "C max", target = "DemoTerm", kind = "split_learn", reason = "confirmed_rule_split_match",
      split = { rule_id = "r-split", expected_revision = 2, candidate_rule_ids = { "r-split" },
        proposed_source = "C max", rule_source = "Cmax", applicable = true } },
    { source = "C max", target = "DemoTerm", kind = "split_learn", reason = "confirmed_rule_split_match",
      split = { rule_id = "r-split", proposed_source = "C max", applicable = true } },
  })
  support.eq(added, 2, "split candidate does not collide with ordinary candidate; duplicate split deduped")
  local session_items = smod.session_candidates("prj-split-unit")
  support.eq(session_items[2].split.rule_id, "r-split", "session split metadata kept")
  support.truthy(smod.remember_split_reverse({
    rule_id = "r-split", expected_revision = 3, source = "Cmax",
    match_mode = "exact", target = "DemoTerm",
  }), "remember split reverse")
  support.eq(smod.split_reverse_for_rule("r-split").expected_revision, 3, "reverse descriptor retrievable by rule")
  support.eq(#smod.list_split_reverses(), 1, "reverse list contains one entry")
  support.eq(smod.remove_split_candidates_for_rule("r-split"), 1, "stale split candidates removed by rule id")
  support.eq(#smod.session_candidates("prj-split-unit"), 1, "ordinary candidate untouched")
  smod.clear_session_candidates(nil)
  support.eq(#smod.list_split_reverses(), 0, "clear session also clears in-memory reverses")
  smod.clear_session_candidates("prj-split-unit")

  vim.system = original_system

  -- DeepSeek preprocessing: active memory avoids a second built-in terms.correct pass.
  local deepseek = require("s2t.ai.deepseek")
  local terms = require("s2t.text.terms")
  local sanitize = require("s2t.text.sanitize")
  local sample = "用狗打开Google /tmp/牛维姆 --port 1"
  support.configure({ memory = { mode = "off" } })
  local off_expected = sanitize.sanitize_for_vibe_coding(terms.correct(sample))
  support.eq(deepseek.preprocess_text(sample, "vibe coding", require("s2t.config").get()), off_expected,
    "off preserves built-in term correction")
  support.configure({ memory = { mode = "active" } })
  local active_expected = sanitize.sanitize_for_vibe_coding(sample)
  local active_actual = deepseek.preprocess_text(sample, "vibe coding", require("s2t.config").get())
  support.eq(active_actual, active_expected,
    "active skips second built-in term correction (including 狗 -> Go)")
  support.truthy(off_expected ~= active_expected, "built-in correction actually differed")
  support.configure({ memory = { mode = "off" } })
end

local ok, err = xpcall(main, debug.traceback)
if not ok then
  error(err)
end
