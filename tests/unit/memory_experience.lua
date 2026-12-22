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

local function main()
  support.configure({ memory = { mode = "off" } })
  local cfg = require("s2t.config").get()

  -- New config defaults and schema validation.
  support.eq(cfg.memory.suggestions, true, "suggestions default on")
  support.eq(cfg.memory.smart_format, true, "smart format default on")
  support.eq(cfg.memory.context.project, true, "project context default on")
  support.eq(cfg.memory.context.document, true, "document context default on")
  support.eq(cfg.memory.context.session, true, "session context default on")
  local schema = require("s2t.config.schema")
  local bad = vim.tbl_deep_extend("force", vim.deepcopy(cfg), {
    memory = { suggestions = "yes", smart_format = 1, context = { project = "no" } },
  })
  local errors = table.concat(schema.validate_config(bad), "\n")
  support.truthy(errors:find("memory.suggestions", 1, true), "non-boolean suggestions rejected")
  support.truthy(errors:find("memory.smart_format", 1, true), "non-boolean smart_format rejected")
  support.truthy(errors:find("memory.context.project", 1, true), "non-boolean context.project rejected")
  local good = vim.tbl_deep_extend("force", vim.deepcopy(cfg), {
    memory = { suggestions = false, smart_format = false, context = { document = false } },
  })
  support.eq(#schema.validate_config(good), 0, "valid new switches accepted")

  -- Context module: project registry, document terms, session terms.
  local context = require("s2t.memory.context")
  context._reset()

  local repo = support.root .. "/ctx-repo"
  local nested = repo .. "/a/b"
  vim.fn.mkdir(nested, "p")
  vim.fn.mkdir(repo .. "/.git", "p")
  support.eq(context.find_root(nested), vim.fn.fnamemodify(repo, ":p"):gsub("/$", ""),
    "find_root walks up to .git")
  local project = context.project_for_dir(nested)
  support.truthy(project ~= nil and type(project.id) == "string" and project.id:match("^prj%-"),
    "project id generated")
  local again = context.project_for_dir(repo)
  support.eq(again.id, project.id, "same root reuses the same opaque id")
  local registry_file = cfg.paths.base_dir .. "/memory-projects.json"
  support.truthy(vim.fn.filereadable(registry_file) == 1, "registry persisted")
  local registry = vim.json.decode(support.read_file(registry_file))
  support.eq(registry.projects[project.root].id, project.id, "registry maps root to id")
  local other = context.project_for_dir(support.root .. "/ctx-other")
  support.truthy(other.id ~= project.id, "different roots get different ids")
  context._reset()
  local reloaded = context.project_for_dir(nested)
  support.eq(reloaded.id, project.id, "registry survives module reset (file reload)")

  -- Document terms: paired alias forms plus frequent tokens, capped and deduped.
  local doc = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(doc, 0, -1, false, {
    "本文介绍 Neovim（牛维姆）编辑器与 Claude Code（克劳德扣）。",
    "Banana 插件依赖 Banana API，Banana 也需要配置。",
  })
  local terms = context.document_terms(doc)
  local by_target = {}
  for _, item in ipairs(terms) do
    by_target[item.target] = item
  end
  support.eq(by_target["Neovim"] ~= nil and by_target["Neovim"].alias, "牛维姆",
    "paired latin（cjk）target/alias extracted")
  support.eq(by_target["牛维姆"], nil, "alias is not emitted as its own target")
  support.truthy(by_target["Banana"] ~= nil, "frequent latin token extracted")
  support.truthy(#terms <= 32, "document terms capped at 32")
  vim.api.nvim_buf_delete(doc, { force = true })

  -- Session terms: TTL, LRU cap, project switch clears.
  context.add_session_term("p1", "牛维姆", "Neovim")
  context.add_session_term("p1", "克劳德扣", "Claude Code")
  local session_terms = context.session_terms()
  support.eq(#session_terms, 2, "two session terms recorded")
  support.eq(session_terms[1].source, "克劳德扣", "newest term first")
  context.add_session_term("p2", "狗", "Go")
  support.eq(#context.session_terms(), 1, "project switch clears session terms")
  context.add_session_term("p2", "x" .. string.rep("y", 300), "Go")
  for i = 1, 70 do
    context.add_session_term("p2", "src" .. i, "dst" .. i)
  end
  support.eq(#context.session_terms(), 64, "session terms capped at 64")
  context.clear_session_terms()
  support.eq(#context.session_terms(), 0, "clear empties session terms")

  -- Revision cache.
  context.set_project_revision("prj-x", 3)
  support.eq(context.project_revision("prj-x"), 3, "revision cached")
  context.invalidate_project_revision("prj-x")
  support.eq(context.project_revision("prj-x"), nil, "revision invalidated")
  support.eq(context.project_cli_registered("prj-default"), false,
    "local project id not CLI-registered by default")
  support.eq(context.project_cli_registered("prj-x"), true,
    "project revision response marks project CLI-registered")
  context.set_project_cli_registered("prj-default", true)
  support.eq(context.project_cli_registered("prj-default"), true, "project marked CLI-registered")
  context.set_project_cli_registered("prj-default", false)
  support.eq(context.project_cli_registered("prj-default"), false, "project CLI registration revoked")

  -- Session: excluded edits (accepted suggestions / tool formatting) are
  -- reverted from the learn snapshot; project_id rides in the payload.
  local session_mod = require("s2t.memory.session")
  local s = session_mod.new({
    utterance_id = "u-x1",
    event_id = "e-x1",
    project_id = "prj-1",
  })
  s:on_correct_result({
    v = 1,
    text = "用牛维姆写代码",
    applied = {},
    db_generation = "g-x",
    not_ready = false,
  }, "observe")
  s:set_before("用牛维姆写代码")
  -- User accepts a suggestion replacing 牛维姆 -> Neovim at bytes [3, 12),
  -- then makes their own edit (append 了): the accepted suggestion must be
  -- excluded from the learn snapshot while the human edit stays.
  s:record_excluded_edit(3, 12, "Neovim", "牛维姆")
  local payload = s:finalize_payload("用Neovim写代码了")
  support.truthy(payload ~= nil, "excluded-edit session still finalizes")
  support.eq(payload.segments[1].before, "用牛维姆写代码", "before keeps displayed text")
  support.eq(payload.segments[1].after, "用牛维姆写代码了", "accepted suggestion excluded from learn after")
  support.eq(payload.project_id, "prj-1", "project id in learn payload")

  -- Accepted suggestion as the only change: nothing human to learn.
  local s1b = session_mod.new({ utterance_id = "u-x1b", event_id = "e-x1b" })
  s1b:on_correct_result({
    v = 1,
    text = "用牛维姆写代码",
    applied = {},
    db_generation = "g-x",
    not_ready = false,
  }, "observe")
  s1b:set_before("用牛维姆写代码")
  s1b:record_excluded_edit(3, 12, "Neovim", "牛维姆")
  support.eq(s1b:finalize_payload("用Neovim写代码"), nil, "suggestion-only change submits nothing")

  -- Stale excluded edit (slice mismatch) is skipped rather than corrupting.
  local s2 = session_mod.new({ utterance_id = "u-x2", event_id = "e-x2" })
  s2:on_correct_result({
    v = 1,
    text = "abc",
    applied = {},
    db_generation = "g-x2",
    not_ready = false,
  }, "observe")
  s2:set_before("abc")
  s2:record_excluded_edit(0, 3, "xyz", "abc")
  local payload2 = s2:finalize_payload("user edited differently")
  support.truthy(payload2 ~= nil, "stale excluded edit still finalizes")
  support.eq(payload2.segments[1].after, "user edited differently", "stale excluded edit skipped")

  -- Client: experience passthrough and format with a fake vim.system.
  local client = require("s2t.memory.client")
  local original_system = vim.system
  local command_seen, stdin_seen
  local mode = "ok"
  vim.system = function(command, opts, on_exit)
    command_seen = vim.deepcopy(command)
    stdin_seen = opts and opts.stdin
    local function reply(value)
      vim.schedule(function()
        on_exit({ code = 0, stdout = vim.json.encode(value), stderr = "" })
      end)
    end
    if mode == "ok" then
      reply({ v = 1, text = "用牛维姆", applied = {}, db_generation = "g-fake", not_ready = false })
    elseif mode == "experience" then
      reply({
        v = 1,
        text = "用牛维姆",
        applied = {},
        db_generation = "g-fake",
        not_ready = false,
        project_revision = 2,
      })
    elseif mode == "learn_ok" then
      reply({
        v = 1,
        duplicate = false,
        stale_generation = false,
        stale_event = false,
        candidates = 0,
        paused = 0,
        skipped = {},
      })
    elseif mode == "format_ok" then
      reply({ v = 1, status = "ok", text = "用 Neovim 写代码", edits = {
        { start = 3, ["end"] = 3, replacement = " " },
        { start = 9, ["end"] = 9, replacement = " " },
      } })
    elseif mode == "format_unavailable" then
      reply({ v = 1, status = "unavailable", text = stdin_seen and vim.json.decode(stdin_seen).text or "", edits = {} })
    elseif mode == "format_bad" then
      reply({ v = 1, status = "ok", text = "wrong", edits = {
        { start = 5, ["end"] = 1, replacement = " " },
      } })
    elseif mode == "analyze_ok" then
      reply({
        v = 1,
        raw_changes = {
          { before_bytes = { 3, 12 }, after_bytes = { 3, 6 }, from = "牛维姆", to = "Vim" },
        },
        decisions = {
          { change_ids = { 0 }, kind = "candidate", from = "牛维姆", to = "Vim",
            reason = "term_like", before_bytes = { 3, 12 }, after_bytes = { 3, 6 } },
          { change_ids = {}, kind = "skip", from = "x", to = "y", reason = "single_grapheme" },
        },
      })
    elseif mode == "analyze_bad" then
      reply({
        v = 1,
        raw_changes = { { before_bytes = { 0, 99 }, after_bytes = { 0, 1 }, from = "a", to = "b" } },
        decisions = { { change_ids = { 5 }, kind = "candidate", from = "a", to = "b", reason = "term_like" } },
      })
    end
    return { kill = function() end }
  end

  local fake_cfg = { bin = "s2t-memory", data_dir = "/tmp/x", timeout_ms = 50 }
  context.set_project_cli_registered("prj-9", true)
  local ok, err, res = await(function(cb)
    client.correct(fake_cfg, {
      text = "用牛维姆",
      project_id = "prj-9",
      project_revision = 1,
      document_terms = { { target = "Neovim", alias = "牛维姆" }, { target = "" } },
      session_terms = { { source = "狗", target = "Go", age_seconds = 10 } },
      document_enabled = false,
      bogus_switch = true,
    }, cb)
  end)
  support.truthy(ok, "experience correct accepted")
  local sent = vim.json.decode(stdin_seen)
  support.eq(sent.experience.project_id, "prj-9", "project id sent")
  support.eq(sent.experience.project_revision, 1, "project revision sent")
  support.eq(#sent.experience.document_terms, 1, "malformed document term dropped")
  support.eq(sent.experience.document_terms[1].alias, "牛维姆", "document alias sent")
  support.eq(sent.experience.session_terms[1].age_seconds, 10, "session term age sent")
  support.eq(sent.experience.document_enabled, false, "switch sent")
  support.eq(sent.experience.bogus_switch, nil, "unknown switch not forwarded")

  -- Unregistered adapter-local project ids must not reach the CLI: the real
  -- CLI rejects them with not_found and drops the whole correction request.
  mode = "ok"
  ok, err, res = await(function(cb)
    client.correct(fake_cfg, {
      text = "用牛维姆",
      project_id = "prj-unregistered",
      project_revision = 3,
      document_terms = { { target = "Neovim" } },
      session_terms = { { source = "牛维姆", target = "Neovim", age_seconds = 5 } },
    }, cb)
  end)
  support.truthy(ok, "correct with unregistered project accepted")
  local sent_unregistered = vim.json.decode(stdin_seen)
  support.eq(sent_unregistered.experience.project_id, nil,
    "unregistered project_id is not sent to correct")
  support.eq(sent_unregistered.experience.project_revision, nil,
    "project_revision dropped with unregistered project")
  support.eq(#sent_unregistered.experience.document_terms, 1,
    "document terms still sent without registered project")
  support.eq(#sent_unregistered.experience.session_terms, 1,
    "session terms still sent without registered project")

  mode = "learn_ok"
  ok, err, res = await(function(cb)
    client.learn(fake_cfg, {
      v = 1,
      event_id = "e-learn-unreg",
      created_at = "2026-12-21T00:00:00Z",
      utterance_id = "u-learn-unreg",
      db_generation = "g-fake",
      project_id = "prj-unregistered",
      segments = { { stage = "asr", before = "a", after = "b", applied = {} } },
    }, cb)
  end)
  support.truthy(ok, "learn with unregistered project accepted")
  local sent_learn = vim.json.decode(stdin_seen)
  support.eq(sent_learn.experience and sent_learn.experience.project_id or nil, nil,
    "unregistered project_id is not sent to learn")

  mode = "experience"
  ok, err, res = await(function(cb)
    client.correct(fake_cfg, { text = "用牛维姆", project_id = "prj-9" }, cb)
  end)
  support.truthy(ok, "project_revision response accepted")
  support.eq(res.project_revision, 2, "project_revision surfaced")

  mode = "format_ok"
  ok, err, res = await(function(cb)
    client.format(fake_cfg, { text = "用Neovim写代码" }, cb)
  end)
  support.truthy(ok, "format ok response accepted")
  support.eq(res.status, "ok", "format status ok")
  support.eq(res.text, "用 Neovim 写代码", "format text reconstructed")
  support.eq(command_seen[4], "format", "format subcommand argv")
  local sent_format = vim.json.decode(stdin_seen)
  support.eq(sent_format.v, 1, "format request protocol version")
  support.eq(sent_format.text, "用Neovim写代码", "format request text")

  mode = "format_unavailable"
  ok, err, res = await(function(cb)
    client.format(fake_cfg, { text = "原文" }, cb)
  end)
  support.truthy(ok, "format unavailable accepted")
  support.eq(res.status, "unavailable", "unavailable status surfaced")
  support.eq(#res.edits, 0, "unavailable has no edits")

  mode = "format_bad"
  ok, err = await(function(cb)
    client.format(fake_cfg, { text = "用Neovim写代码" }, cb)
  end)
  support.eq(ok, false, "invalid format edits rejected")
  support.eq(err.code, "invalid_response", "bad format error code")

  mode = "analyze_ok"
  ok, err, res = await(function(cb)
    client.analyze(fake_cfg, { before = "用牛维姆打开", after = "用Vim打开", applied = {} }, cb)
  end)
  support.truthy(ok, "analyze response accepted")
  support.eq(res.decisions[1].kind, "candidate", "analyze candidate surfaced")
  support.eq(command_seen[4], "analyze", "analyze subcommand argv")
  local sent_analyze = vim.json.decode(stdin_seen)
  support.eq(sent_analyze.before, "用牛维姆打开", "analyze before sent")
  support.eq(sent_analyze.after, "用Vim打开", "analyze after sent")
  support.eq(#sent_analyze.applied, 0, "analyze applied sent")

  mode = "analyze_bad"
  ok, err = await(function(cb)
    client.analyze(fake_cfg, { before = "用牛维姆打开", after = "用Vim打开", applied = {} }, cb)
  end)
  support.eq(ok, false, "out-of-range analyze change rejected")
  support.eq(err.code, "invalid_response", "bad analyze error code")

  vim.system = original_system

  -- Session: unchanged applied hits still produce a kept-feedback payload.
  local sr = session_mod.new({ utterance_id = "u-keep", event_id = "e-keep" })
  local display = "用Neovim和Neovim看"
  local refs = {
    { occurrence_id = "occ-1", rule_id = "r-1", revision = 2, from = "牛维姆", to = "Neovim",
      source_bytes = { 3, 12 }, display_bytes = { 3, 9 } },
    { occurrence_id = "occ-2", rule_id = "r-1", revision = 2, from = "牛维姆", to = "Neovim",
      source_bytes = { 15, 24 }, display_bytes = { 12, 18 } },
  }
  sr:on_correct_result({ v = 1, text = display, applied = refs, db_generation = "g-1", not_ready = false }, "active")
  sr:set_before(display)
  local keep_payload = sr:finalize_payload(display)
  support.truthy(keep_payload ~= nil, "unchanged hits submit kept feedback")
  support.eq(keep_payload.segments[1].before, display, "kept before")
  support.eq(keep_payload.segments[1].after, display, "kept after")
  support.eq(#keep_payload.segments[1].applied, 2, "both applied refs submitted")

  -- Restoring one occurrence transforms before and drops only that ref.
  local sr2 = session_mod.new({ utterance_id = "u-r", event_id = "e-r" })
  sr2:on_correct_result({ v = 1, text = display, applied = refs, db_generation = "g-1", not_ready = false }, "active")
  sr2:set_before(display)
  support.eq(sr2:restore_once(refs[2]), true, "restore second occurrence")
  local restore_payload = sr2:finalize_payload("用Neovim和牛维姆看")
  support.eq(restore_payload.segments[1].before, "用Neovim和牛维姆看", "restored before excludes correction")
  support.eq(restore_payload.segments[1].after, "用Neovim和牛维姆看", "restored after")
  support.eq(#restore_payload.segments[1].applied, 1, "restored ref removed")
  support.eq(restore_payload.segments[1].applied[1].occurrence_id, "occ-1", "other ref kept")

  -- Undoing a restore brings the exclusion list back before finalize.
  local sr3 = session_mod.new({ utterance_id = "u-u", event_id = "e-u" })
  sr3:on_correct_result({ v = 1, text = display, applied = refs, db_generation = "g-1", not_ready = false }, "active")
  sr3:set_before(display)
  sr3:restore_once(refs[1])
  support.eq(sr3:undo_restore("occ-1"), true, "undo restore")
  local undo_payload = sr3:finalize_payload(display)
  support.eq(#undo_payload.segments[1].applied, 2, "undo restore restores both refs")

  -- Explicit saved hand edits are excluded; explicit failure keeps them;
  -- unknown result skips the affected stage with a warning.
  local function saved_session(final_text)
    local s = session_mod.new({ utterance_id = "u-s", event_id = "e-s" })
    s:on_correct_result({ v = 1, text = "用Neovim打开", applied = {}, db_generation = "g-1", not_ready = false }, "active")
    s:set_before("用Neovim打开")
    local id = s:begin_pending_save({
      source = "Neovim", target = "Vim", stage = "asr",
      edit = { start_pos = 3, end_pos = 6, replacement = "Neovim", original = "Vim",
        after_text = "用Vim打开", stage = "asr" },
    })
    return s, id
  end
  local s_save, id_save = saved_session()
  s_save:resolve_pending_save(id_save, "success", {})
  support.eq(s_save:finalize_payload("用Vim打开"), nil, "saved-only hand edit not resubmitted")
  local s_fail, id_fail = saved_session()
  s_fail:resolve_pending_save(id_fail, "failure", {})
  local fail_payload = s_fail:finalize_payload("用Vim打开")
  support.eq(fail_payload.segments[1].after, "用Vim打开", "explicit failure learns hand edit")
  local s_unknown, id_unknown = saved_session()
  s_unknown:resolve_pending_save(id_unknown, "unknown", {})
  support.eq(s_unknown:finalize_payload("用Vim打开"), nil, "unknown save skips stage")
  local warnings = s_unknown:take_warnings()
  support.eq(warnings[1].code, "save_result_unknown", "unknown save warning recorded")

  -- Analysis snapshot is non-mutating and reports lossless failures.
  local s_an = session_mod.new({ utterance_id = "u-a", event_id = "e-a" })
  s_an:on_correct_result({ v = 1, text = "用Neovim打开", applied = {}, db_generation = "g-1", not_ready = false }, "active")
  s_an:set_before("用Neovim打开")
  local snap = s_an:analysis_snapshot("用Vim打开")
  support.eq(snap.before, "用Neovim打开", "analysis snapshot before")
  support.eq(snap.after, "用Vim打开", "analysis snapshot after")
  support.eq(s_an:finalize_payload("用Neovim打开"), nil, "unchanged no-hit session submits nothing")

  print("ok tests/unit/memory_experience.lua")
end

main()
