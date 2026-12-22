local M = {}

local Session = {}
Session.__index = Session

local function deepcopy(value)
  if type(value) ~= "table" then
    return value
  end
  local out = {}
  for key, item in pairs(value) do
    out[key] = deepcopy(item)
  end
  return out
end

function M.utc_now()
  return os.date("!%Y-%m-%dT%H:%M:%SZ", os.time())
end

local function valid_range(range)
  return type(range) == "table"
    and type(range[1]) == "number"
    and type(range[2]) == "number"
    and range[1] >= 0
    and range[1] <= range[2]
end

---Keep applied refs only when their display byte ranges still match the actual
---text shown in the confirm window. Any mismatch discards the whole feedback
---set for that stage rather than guessing.
function M.validate_applied(displayed, applied)
  if type(displayed) ~= "string" or type(applied) ~= "table" then
    return {}
  end
  local out = {}
  for _, ref in ipairs(applied) do
    if type(ref) ~= "table" or type(ref.to) ~= "string" or not valid_range(ref.display_bytes) then
      return {}
    end
    local start_pos = ref.display_bytes[1]
    local end_pos = ref.display_bytes[2]
    if end_pos > #displayed or displayed:sub(start_pos + 1, end_pos) ~= ref.to then
      return {}
    end
    out[#out + 1] = deepcopy(ref)
  end
  return out
end

function M.new(opts)
  opts = opts or {}
  local uuid = require("s2t.util.uuid")
  local self = setmetatable({
    utterance_id = opts.utterance_id or uuid.v4(),
    event_id = opts.event_id or uuid.v4(),
    created_at = opts.created_at or M.utc_now(),
    history_id = opts.history_id,
    db_generation = nil,
    project_id = type(opts.project_id) == "string" and opts.project_id or nil,
    ready = false,
    segments = {},
    current_stage = "asr",
    polish_count = 0,
    before = nil,
    current_applied = {},
    pending_applied = {},
    excluded_edits = {},
    restorations = {},
    saved_edits = {},
    pending_saves = {},
    pending_save_seq = 0,
    skip_stages = {},
    warnings = {},
    submitted = false,
    discarded = false,
  }, Session)
  return self
end

function Session:set_history_id(id)
  self.history_id = id
end

function Session:on_correct_result(result, mode)
  self.pending_applied = {}
  if type(result) ~= "table" or result.not_ready == true then
    self.ready = false
    self.db_generation = nil
    return
  end
  local generation = result.db_generation
  if generation == vim.NIL then
    generation = nil
  end
  if type(generation) ~= "string" or generation == "" then
    self.ready = false
    self.db_generation = nil
    return
  end
  self.ready = true
  self.db_generation = generation
  if mode == "active" and type(result.applied) == "table" then
    self.pending_applied = result.applied
  end
end

function Session:on_correct_failure()
  self.ready = false
  self.db_generation = nil
  self.pending_applied = {}
end

function Session:set_before(displayed)
  if self.discarded or self.submitted then
    return
  end
  self.before = type(displayed) == "string" and displayed or ""
  self.current_applied = M.validate_applied(self.before, self.pending_applied)
  self.pending_applied = {}
end

function Session:get_current_applied()
  return deepcopy(self.current_applied or {})
end

local function revert_excluded(after, edits)
  if type(after) ~= "string" or type(edits) ~= "table" or #edits == 0 then
    return after
  end
  local ordered = {}
  for _, edit in ipairs(edits) do
    table.insert(ordered, edit)
  end
  table.sort(ordered, function(a, b)
    return a.start_pos > b.start_pos
  end)
  local text = after
  for _, edit in ipairs(ordered) do
    local from = edit.start_pos + 1
    local to = edit.start_pos + #edit.replacement
    if text:sub(from, to) == edit.replacement then
      text = text:sub(1, edit.start_pos) .. edit.original .. text:sub(to + 1)
    end
  end
  return text
end

---Record an adapter-applied change (accepted suggestion or tool formatting)
---so it is excluded from the human-edit snapshot submitted to `learn`.
---`start_pos`/`end_pos` are zero-based half-open byte offsets in the
---displayed text at the time of application; `original` is the text slice
---that was replaced.
function Session:record_excluded_edit(start_pos, end_pos, replacement, original)
  if self.discarded or self.submitted then
    return
  end
  if type(start_pos) ~= "number" or type(end_pos) ~= "number" or start_pos < 0
    or end_pos < start_pos or type(replacement) ~= "string" or type(original) ~= "string" then
    return
  end
  table.insert(self.excluded_edits, {
    start_pos = start_pos,
    end_pos = end_pos,
    replacement = replacement,
    original = original,
  })
end

---Replace the adapter-excluded edit list with positions revalidated by the
---confirm window (positions tracked through user edits). Existing direct-call
---tests keep using record_excluded_edit above.
function Session:set_excluded_edits(edits)
  if self.discarded or self.submitted then
    return
  end
  local out = {}
  if type(edits) == "table" then
    for _, edit in ipairs(edits) do
      if type(edit) == "table" and type(edit.start_pos) == "number"
        and type(edit.end_pos) == "number" and edit.start_pos >= 0
        and edit.end_pos >= edit.start_pos
        and type(edit.replacement) == "string"
        and type(edit.original) == "string" then
        table.insert(out, {
          start_pos = edit.start_pos,
          end_pos = edit.end_pos,
          replacement = edit.replacement,
          original = edit.original,
        })
      end
    end
  end
  self.excluded_edits = out
end

function Session:get_excluded_edits()
  return deepcopy(self.excluded_edits or {})
end

local function find_restoration(self, occurrence_id)
  for i, item in ipairs(self.restorations or {}) do
    if item.occurrence_id == occurrence_id then
      return i, item
    end
  end
  return nil, nil
end

---Mark one applied hit as restored for this send only. The displayed text
---is changed back to `from` by the confirm window; learning reverses the
---correction in its copy of `before` and drops the applied reference so this
---occurrence produces neither kept nor reverted feedback.
function Session:restore_once(ref)
  if self.discarded or self.submitted or self.before == nil then
    return false, "not_ready"
  end
  if type(ref) ~= "table" or type(ref.occurrence_id) ~= "string"
    or type(ref.display_bytes) ~= "table" or not valid_range(ref.display_bytes)
    or type(ref.from) ~= "string" or type(ref.to) ~= "string" then
    return false, "invalid_ref"
  end
  if self.current_stage ~= "asr" then
    return false, "not_asr"
  end
  local start_pos, end_pos = ref.display_bytes[1], ref.display_bytes[2]
  if end_pos > #self.before or self.before:sub(start_pos + 1, end_pos) ~= ref.to then
    return false, "stale"
  end
  local existing_index = find_restoration(self, ref.occurrence_id)
  if existing_index then
    return true
  end
  local found = false
  for _, applied in ipairs(self.current_applied or {}) do
    if applied.occurrence_id == ref.occurrence_id and applied.rule_id == ref.rule_id
      and applied.revision == ref.revision
      and applied.display_bytes[1] == start_pos and applied.display_bytes[2] == end_pos then
      found = true
      break
    end
  end
  if not found then
    return false, "stale_applied"
  end
  for _, item in ipairs(self.restorations) do
    local s2, e2 = item.display_bytes[1], item.display_bytes[2]
    if start_pos < e2 and s2 < end_pos then
      return false, "overlap"
    end
  end
  table.insert(self.restorations, {
    occurrence_id = ref.occurrence_id,
    rule_id = ref.rule_id,
    revision = ref.revision,
    from = ref.from,
    to = ref.to,
    source_bytes = deepcopy(ref.source_bytes),
    display_bytes = { start_pos, end_pos },
  })
  return true
end

function Session:undo_restore(occurrence_id)
  if self.discarded or self.submitted then
    return false
  end
  local index = find_restoration(self, occurrence_id)
  if not index then
    return false
  end
  table.remove(self.restorations, index)
  return true
end

function Session:get_restorations()
  return deepcopy(self.restorations or {})
end

function Session:is_restored(occurrence_id)
  local index = find_restoration(self, occurrence_id)
  return index ~= nil
end

---Defer learning while an explicit rule save is in flight. `info` carries
---the manual edit identification used to exclude it on success.
function Session:begin_pending_save(info)
  if self.discarded or self.submitted then
    return nil
  end
  self.pending_save_seq = (self.pending_save_seq or 0) + 1
  local id = self.pending_save_seq
  self.pending_saves[id] = {
    id = id,
    info = deepcopy(info or {}),
    status = "pending",
  }
  return id
end

---Resolve a pending explicit save. `outcome` is "success", "failure" or
---"unknown". Returns true when no pending saves remain.
function Session:resolve_pending_save(id, outcome, info)
  local entry = self.pending_saves and self.pending_saves[id]
  if not entry then
    return self:pending_save_count() == 0
  end
  entry.status = outcome
  entry.result = deepcopy(info or {})
  if outcome == "success" then
    local edit = entry.result.edit or entry.info.edit
    local source = entry.result.source or entry.info.source
    local target = entry.result.target or entry.info.target
    if type(edit) == "table" then
      table.insert(self.saved_edits, {
        start_pos = edit.start_pos,
        end_pos = edit.end_pos,
        replacement = edit.replacement,
        original = edit.original,
        after_text = edit.after_text,
        stage = edit.stage or "asr",
        source = edit.source or source,
        target = edit.target or target,
      })
    elseif type(entry.info) == "table" then
      table.insert(self.saved_edits, {
        ambiguous = true,
        stage = entry.info.stage or "asr",
        source = source,
        target = target,
      })
    end
  elseif outcome == "unknown" then
    local stage = entry.result.stage or entry.info.stage or "asr"
    self.skip_stages[stage] = entry.result.reason or "save_result_unknown"
  end
  self.pending_saves[id] = nil
  return self:pending_save_count() == 0
end

function Session:pending_save_count()
  local count = 0
  for _, entry in pairs(self.pending_saves or {}) do
    if entry.status == "pending" then
      count = count + 1
    end
  end
  return count
end

function Session:has_pending_saves()
  return self:pending_save_count() > 0
end

---Mark (or clear) the current stage as unlearnable because a lossless
---snapshot cannot be produced (e.g. overlapping tool edits).
function Session:set_stage_skip(reason)
  if self.discarded or self.submitted or self.before == nil then
    return
  end
  if type(reason) == "string" and reason ~= "" then
    self.skip_stages[self.current_stage] = reason
  else
    self.skip_stages[self.current_stage] = nil
  end
end

function Session:add_warning(code)
  table.insert(self.warnings, { stage = self.current_stage, code = code })
end

function Session:take_warnings()
  local out = deepcopy(self.warnings or {})
  self.warnings = {}
  return out
end

---Compute the learning-stage before/applied pair after removing one-shot
---restorations. Returns nil + reason when the transformation cannot be done
---losslessly; callers skip the affected stage rather than learning wrong data.
local function transform_before(self)
  local before = self.before
  local applied = deepcopy(self.current_applied or {})
  local restorations = self.restorations or {}
  if #restorations == 0 then
    return before, applied, nil
  end
  local removed = {}
  for _, restoration in ipairs(restorations) do
    local ref = nil
    for _, item in ipairs(applied) do
      if item.occurrence_id == restoration.occurrence_id then
        ref = item
        break
      end
    end
    if not ref then
      return nil, nil, "restore_ref_missing"
    end
    local start_pos, end_pos = restoration.display_bytes[1], restoration.display_bytes[2]
    if ref.display_bytes[1] ~= start_pos or ref.display_bytes[2] ~= end_pos
      or ref.from ~= restoration.from or ref.to ~= restoration.to then
      return nil, nil, "restore_ref_mismatch"
    end
    if start_pos < 0 or end_pos > #before or before:sub(start_pos + 1, end_pos) ~= ref.to then
      return nil, nil, "restore_stale"
    end
    removed[restoration.occurrence_id] = true
  end
  local ordered = {}
  for _, restoration in ipairs(restorations) do
    ordered[#ordered + 1] = restoration
  end
  table.sort(ordered, function(a, b)
    return a.display_bytes[1] < b.display_bytes[1]
  end)
  for i = 2, #ordered do
    if ordered[i].display_bytes[1] < ordered[i - 1].display_bytes[2] then
      return nil, nil, "restore_overlap"
    end
  end
  local transformed = before
  for i = #ordered, 1, -1 do
    local restoration = ordered[i]
    local start_pos, end_pos = restoration.display_bytes[1], restoration.display_bytes[2]
    transformed = transformed:sub(1, start_pos) .. restoration.from .. transformed:sub(end_pos + 1)
  end
  local filtered = {}
  for _, ref in ipairs(applied) do
    if not removed[ref.occurrence_id] then
      local delta = 0
      local overlap = false
      for _, restoration in ipairs(ordered) do
        local rs, re = restoration.display_bytes[1], restoration.display_bytes[2]
        if re <= ref.display_bytes[1] then
          delta = delta + (#restoration.from - #restoration.to)
        elseif rs < ref.display_bytes[2] then
          overlap = true
          break
        end
      end
      if overlap then
        return nil, nil, "restore_overlap"
      end
      local copy = deepcopy(ref)
      copy.display_bytes = {
        ref.display_bytes[1] + delta,
        ref.display_bytes[2] + delta,
      }
      local ds, de = copy.display_bytes[1], copy.display_bytes[2]
      if ds < 0 or de > #transformed or transformed:sub(ds + 1, de) ~= copy.to then
        return nil, nil, "restore_stale"
      end
      filtered[#filtered + 1] = copy
    end
  end
  return transformed, filtered, nil
end

local function count_plain(haystack, needle)
  if type(needle) ~= "string" or needle == "" then
    return 0, {}
  end
  local positions = {}
  local init = 1
  while true do
    local pos = haystack:find(needle, init, true)
    if not pos then
      break
    end
    positions[#positions + 1] = pos - 1
    init = pos + 1
  end
  return #positions, positions
end

---Build the revert list for the current stage: adapter-excluded edits plus
---explicitly saved manual edits. Saved edits that cannot be located uniquely
---or overlap other reverts cause the stage to be skipped.
local function collect_reverts(self, text)
  local reverts = {}
  for _, edit in ipairs(self.excluded_edits or {}) do
    reverts[#reverts + 1] = {
      start_pos = edit.start_pos,
      end_pos = edit.end_pos,
      replacement = edit.replacement,
      original = edit.original,
      kind = "excluded",
    }
  end
  local skip_reason = nil
  if self.current_stage == "asr" then
    for _, saved in ipairs(self.saved_edits or {}) do
      if saved.ambiguous then
        skip_reason = skip_reason or "saved_edit_unlocatable"
      else
        local start_pos, end_pos = saved.start_pos, saved.end_pos
        local located = false
        if type(saved.after_text) == "string" and saved.after_text == text
          and type(start_pos) == "number" and type(end_pos) == "number"
          and start_pos >= 0 and end_pos <= #text
          and text:sub(start_pos + 1, end_pos) == saved.original then
          located = true
        else
          local count, positions = count_plain(text, saved.original or "")
          if count == 1 then
            start_pos = positions[1]
            end_pos = start_pos + #saved.original
            located = true
          end
        end
        if not located then
          skip_reason = skip_reason or "saved_edit_unlocatable"
        else
          -- Apply-reverts semantics: current text slice is `replacement`,
          -- restored text is `original` (swap vs the saved before/after view).
          reverts[#reverts + 1] = {
            start_pos = start_pos,
            end_pos = end_pos,
            replacement = saved.original,
            original = saved.replacement,
            kind = "saved",
          }
        end
      end
    end
  end
  return reverts, skip_reason
end

local function has_duplicate_or_overlap(reverts)
  local valid = {}
  for _, edit in ipairs(reverts) do
    if type(edit.start_pos) == "number" and type(edit.end_pos) == "number"
      and edit.start_pos >= 0 and edit.end_pos >= edit.start_pos then
      valid[#valid + 1] = {
        edit = edit,
        start_pos = edit.start_pos,
        end_pos = edit.start_pos + #(type(edit.replacement) == "string" and edit.replacement or ""),
        kind = edit.kind,
      }
    end
  end
  table.sort(valid, function(a, b)
    if a.start_pos ~= b.start_pos then
      return a.start_pos < b.start_pos
    end
    return a.end_pos < b.end_pos
  end)
  for i = 2, #valid do
    if valid[i].start_pos < valid[i - 1].end_pos then
      for _, edit in ipairs(valid) do
        if edit.kind == "saved" then
          return true
        end
      end
      -- Overlapping tool edits are not losslessly revertible either.
      return true
    end
  end
  return false
end

local function apply_reverts(text, reverts)
  if type(text) ~= "string" or type(reverts) ~= "table" or #reverts == 0 then
    return text
  end
  local ordered = {}
  for _, edit in ipairs(reverts) do
    ordered[#ordered + 1] = edit
  end
  table.sort(ordered, function(a, b)
    return a.start_pos > b.start_pos
  end)
  local out = text
  for _, edit in ipairs(ordered) do
    if type(edit.start_pos) == "number" and type(edit.replacement) == "string"
      and type(edit.original) == "string" then
      local from = edit.start_pos + 1
      local to = edit.start_pos + #edit.replacement
      if to <= #out and out:sub(from, to) == edit.replacement then
        out = out:sub(1, edit.start_pos) .. edit.original .. out:sub(to + 1)
      end
    end
  end
  return out
end

---Build a non-mutating analysis/learning snapshot for the current text.
---Returns nil, reason when the current stage cannot be represented
---losslessly (callers skip learning and inform the user).
function Session:build_snapshot(current_text, dry_run)
  if self.before == nil or self.discarded or self.submitted then
    return nil, "not_ready"
  end
  local current_stage = self.current_stage
  if self.skip_stages[current_stage] then
    return nil, self.skip_stages[current_stage]
  end
  local before, applied, err = transform_before(self)
  if not before then
    return nil, err
  end
  local text = type(current_text) == "string" and current_text or before
  local reverts, skip_reason = collect_reverts(self, text)
  if skip_reason then
    if not dry_run then
      self.skip_stages[current_stage] = skip_reason
    end
    return nil, skip_reason
  end
  if has_duplicate_or_overlap(reverts) then
    if not dry_run then
      self.skip_stages[current_stage] = "overlap_unavailable"
    end
    return nil, "overlap_unavailable"
  end
  -- Validate non-excluded reverts strictly; excluded edits keep legacy
  -- stale-edit-skip semantics.
  for _, edit in ipairs(reverts) do
    if edit.kind == "saved" then
      local from = edit.start_pos + 1
      local to = edit.start_pos + #edit.replacement
      if to > #text or text:sub(from, to) ~= edit.replacement then
        if not dry_run then
          self.skip_stages[current_stage] = "saved_edit_stale"
        end
        return nil, "saved_edit_stale"
      end
    end
  end
  local after = apply_reverts(text, reverts)
  return {
    stage = current_stage,
    before = before,
    after = after,
    applied = applied,
  }
end

---Non-mutating pair used by `analyze` (returns nil + reason on skip).
function Session:analysis_snapshot(current_text)
  local snapshot, err = self:build_snapshot(current_text, true)
  if not snapshot then
    return nil, err
  end
  return {
    before = snapshot.before,
    after = snapshot.after,
    applied = snapshot.applied,
  }
end

local function append_current(self, after)
  if self.before == nil then
    return
  end
  local before = self.before
  if type(after) ~= "string" then
    after = before
  end
  local snapshot, err = self:build_snapshot(after)
  if not snapshot then
    table.insert(self.warnings, { stage = self.current_stage, code = err or "stage_skipped" })
    self.before = nil
    self.current_applied = {}
    self.excluded_edits = {}
    self.restorations = {}
    self.saved_edits = {}
    return
  end
  self.segments[#self.segments + 1] = snapshot
  self.before = nil
  self.current_applied = {}
  self.excluded_edits = {}
  self.restorations = {}
  self.saved_edits = {}
end

local function advance_stage(self)
  if self.current_stage == "asr" then
    self.polish_count = self.polish_count + 1
    self.current_stage = "polish_" .. tostring(self.polish_count)
    return
  end
  local existing = tonumber(self.current_stage:match("^polish_(%d+)$")) or self.polish_count
  self.polish_count = existing + 1
  self.current_stage = "polish_" .. tostring(self.polish_count)
end

---Called when the user sends the current confirm text to polish. The human
---edit up to that point is a completed stage; the next confirm captures the
---actual displayed model result as the next stage's before.
function Session:on_polish(final_text)
  if self.discarded or self.submitted then
    return
  end
  append_current(self, final_text)
  advance_stage(self)
end

local function has_changes(segments)
  for _, segment in ipairs(segments) do
    if segment.before ~= segment.after then
      return true
    end
    if type(segment.applied) == "table" and #segment.applied > 0 then
      return true
    end
  end
  return false
end

local function build_payload(self, segments)
  local payload = {
    v = 1,
    event_id = self.event_id,
    created_at = self.created_at,
    utterance_id = self.utterance_id,
    db_generation = self.db_generation,
    segments = segments,
  }
  if type(self.project_id) == "string" and self.project_id ~= "" then
    payload.project_id = self.project_id
  end
  return payload
end

function Session:clear_sensitive()
  self.segments = {}
  self.before = nil
  self.current_applied = {}
  self.pending_applied = {}
  self.excluded_edits = {}
  self.restorations = {}
  self.saved_edits = {}
  self.skip_stages = {}
end

function Session:discard()
  self.discarded = true
  self:clear_sensitive()
end

---Terminal success from a confirm window. Records the last stage before ->
---after and returns the single learn payload, or nil when nothing changed,
---learning is disabled, or this session already submitted/discarded.
function Session:finalize_payload(final_text)
  if self.discarded or self.submitted or not self.ready or not self.db_generation then
    self:discard()
    return nil
  end
  append_current(self, final_text)
  if not has_changes(self.segments) then
    self:discard()
    return nil
  end
  self.submitted = true
  local payload = build_payload(self, deepcopy(self.segments))
  self:clear_sensitive()
  return payload
end

---Terminal success when the last action applied a programmatic result (for
---example a locally applied polish result). Only completed human stages are
---submitted; model output is never turned into a rule candidate.
function Session:finalize_recorded_payload()
  if self.discarded or self.submitted or not self.ready or not self.db_generation then
    self:discard()
    return nil
  end
  self.before = nil
  self.current_applied = {}
  self.pending_applied = {}
  self.excluded_edits = {}
  self.restorations = {}
  self.saved_edits = {}
  if not has_changes(self.segments) then
    self:discard()
    return nil
  end
  self.submitted = true
  local payload = build_payload(self, deepcopy(self.segments))
  self:clear_sensitive()
  return payload
end

-- Module-level, in-memory transient suggestion store (per project, current
-- Neovim session only). Used to surface post-send learn candidates in the
-- management panel without persisting any word forms.
local transient_candidates = {}
local split_reverses = {}
local split_reverse_order = {}

local function clean_split_meta(split)
  if type(split) ~= "table" then
    return nil
  end
  local ids = {}
  for _, id in ipairs(type(split.candidate_rule_ids) == "table" and split.candidate_rule_ids or {}) do
    if type(id) == "string" and id ~= "" and #ids < 32 then
      ids[#ids + 1] = id
    end
  end
  return {
    rule_id = type(split.rule_id) == "string" and split.rule_id or nil,
    expected_revision = type(split.expected_revision) == "number" and split.expected_revision or nil,
    candidate_rule_ids = ids,
    proposed_source = type(split.proposed_source) == "string" and split.proposed_source or "",
    rule_source = type(split.rule_source) == "string" and split.rule_source or "",
    joined_source = type(split.joined_source) == "string" and split.joined_source or nil,
    old_match_mode = type(split.old_match_mode) == "string" and split.old_match_mode or nil,
    proposed_match_mode = type(split.proposed_match_mode) == "string" and split.proposed_match_mode or nil,
    applicable = split.applicable == true,
  }
end

local function candidate_dedupe_key(item)
  if type(item.split) == "table" then
    return "split\0" .. tostring(item.split.rule_id or "") .. "\0"
      .. item.source .. "\0" .. item.target
  end
  return item.source .. "\0" .. item.target
end

function M.remember_candidates(project_id, items)
  if type(items) ~= "table" or #items == 0 then
    return 0
  end
  local key = type(project_id) == "string" and project_id or ""
  local list = transient_candidates[key]
  if not list then
    list = {}
    transient_candidates[key] = list
  end
  local seen = {}
  for _, item in ipairs(list) do
    seen[candidate_dedupe_key(item)] = true
  end
  local added = 0
  for _, item in ipairs(items) do
    if type(item) == "table" and type(item.source) == "string" and item.source ~= ""
      and type(item.target) == "string" and item.target ~= "" then
      local dedupe = candidate_dedupe_key(item)
      if not seen[dedupe] then
        seen[dedupe] = true
        list[#list + 1] = {
          source = item.source,
          target = item.target,
          kind = item.kind or "suggestion",
          reason = item.reason,
          recommended_match_mode = item.recommended_match_mode,
          occurrences = item.occurrences,
          project_id = project_id,
          split = clean_split_meta(item.split),
        }
        added = added + 1
      end
    end
  end
  return added
end

function M.session_candidates(project_id)
  local key = type(project_id) == "string" and project_id or ""
  return deepcopy(transient_candidates[key] or {})
end

function M.remove_split_candidates_for_rule(rule_id)
  if type(rule_id) ~= "string" or rule_id == "" then
    return 0
  end
  local removed = 0
  for key, list in pairs(transient_candidates) do
    local kept = {}
    for _, item in ipairs(list) do
      if type(item.split) == "table"
        and (item.split.rule_id == rule_id or vim.tbl_contains(item.split.candidate_rule_ids or {}, rule_id)) then
        removed = removed + 1
      else
        kept[#kept + 1] = item
      end
    end
    transient_candidates[key] = kept
  end
  return removed
end

function M.clear_session_candidates(project_id)
  if project_id == nil then
    transient_candidates = {}
    split_reverses = {}
    split_reverse_order = {}
    return
  end
  transient_candidates[project_id] = nil
end

-- Reverse descriptors contain rule word forms: keep them strictly in memory for
-- the current Neovim session, never persisted or logged.
function M.remember_split_reverse(descriptor)
  if type(descriptor) ~= "table" or type(descriptor.rule_id) ~= "string"
    or descriptor.rule_id == "" then
    return false
  end
  local clean = {
    rule_id = descriptor.rule_id,
    expected_revision = descriptor.expected_revision,
    source = descriptor.source,
    match_mode = descriptor.match_mode,
    target = descriptor.target,
  }
  split_reverses[descriptor.rule_id] = clean
  for i = #split_reverse_order, 1, -1 do
    if split_reverse_order[i] == descriptor.rule_id then
      table.remove(split_reverse_order, i)
    end
  end
  table.insert(split_reverse_order, descriptor.rule_id)
  while #split_reverse_order > 32 do
    local oldest = table.remove(split_reverse_order, 1)
    split_reverses[oldest] = nil
  end
  return true
end

function M.split_reverse_for_rule(rule_id)
  if type(rule_id) ~= "string" then
    return nil
  end
  return deepcopy(split_reverses[rule_id])
end

function M.list_split_reverses()
  local out = {}
  for i = #split_reverse_order, 1, -1 do
    local id = split_reverse_order[i]
    if split_reverses[id] then
      out[#out + 1] = deepcopy(split_reverses[id])
    end
  end
  return out
end

function Session:is_submitted()
  return self.submitted == true
end

function Session:is_discarded()
  return self.discarded == true
end

return M
