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

local function append_current(self, after)
  if self.before == nil then
    return
  end
  local before = self.before
  if type(after) ~= "string" then
    after = before
  end
  after = revert_excluded(after, self.excluded_edits)
  self.excluded_edits = {}
  self.segments[#self.segments + 1] = {
    stage = self.current_stage,
    before = before,
    after = after,
    applied = deepcopy(self.current_applied or {}),
  }
  self.before = nil
  self.current_applied = {}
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
  if not has_changes(self.segments) then
    self:discard()
    return nil
  end
  self.submitted = true
  local payload = build_payload(self, deepcopy(self.segments))
  self:clear_sensitive()
  return payload
end

function Session:is_submitted()
  return self.submitted == true
end

function Session:is_discarded()
  return self.discarded == true
end

return M
