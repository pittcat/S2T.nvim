local support = dofile("tests/support.lua")

local ids = {
  self = "aaaa0001-0000-4000-8000-000000000001",
  browser = "bbbb0001-0000-4000-8000-000000000002",
  claude1 = "cccc0001-0000-4000-8000-000000000003",
  claude2 = "cccc0002-0000-4000-8000-000000000004",
  hidden = "dddd0001-0000-4000-8000-000000000005",
  inactive = "dddd0002-0000-4000-8000-000000000006",
  unselected = "dddd0003-0000-4000-8000-000000000007",
}

local WS = "ws_11111111aaaa4aaa8aaa000000000001"
local WS_HIDDEN = "ws_33333333bbbb4bbb8bbb000000000002"
local WS_OTHER = "ws_44444444cccc4ccc8ccc000000000003"
local LEGACY_WS = "11111111-aaaa-4aaa-8aaa-000000000001"

local PANE1 = "pane_20000000000040008000000000000001"
local PANE2 = "pane_20000000000040008000000000000002"
local PANE3 = "pane_20000000000040008000000000000003"
local PANE4 = "pane_20000000000040008000000000000004"
local PANE5 = "pane_20000000000040008000000000000005"
local SCREEN1 = "screen_10000000000040008000000000000001"
local SCREEN_HIDDEN = "screen_10000000000040008000000000000002"
local SCREEN_OTHER = "screen_10000000000040008000000000000003"

local function leaf(pane_id, tab_ids, active_tab_id)
  return { kind = "leaf", pane_id = pane_id, tab_ids = tab_ids, active_tab_id = active_tab_id }
end

local function snapshot_topology(opts)
  opts = opts or {}
  return {
    workspaces = {
      -- Snapshot focused flags are intentionally stale (window list decides).
      { id = WS, index = 0, name = opts.workspace_title or "S2T.nvim", focused = false,
        extra = { key = LEGACY_WS } },
      { id = WS_HIDDEN, index = 1, name = "Hidden Workspace", focused = true,
        extra = { key = "33333333-bbbb-4bbb-8bbb-000000000002" } },
      { id = WS_OTHER, index = 0, name = "Other Window", focused = false,
        extra = { key = "44444444-cccc-4ccc-8ccc-000000000003" } },
    },
    screens = {
      { id = SCREEN1, workspace_id = WS, index = 0, focused = false,
        layout = {
          active_pane_id = PANE1,
          zoomed_pane_id = nil,
          root = {
            kind = "split",
            first = leaf(PANE1, { "tab_self", "tab_browser" }, "tab_self"),
            second = {
              kind = "split",
              first = leaf(PANE2, { "tab_claude1", "tab_unselected" }, "tab_claude1"),
              second = leaf(PANE3, { "tab_claude2" }, "tab_claude2"),
            },
          },
        } },
      { id = SCREEN_HIDDEN, workspace_id = WS_HIDDEN, index = 0, focused = true,
        layout = { active_pane_id = PANE4, zoomed_pane_id = nil,
          root = leaf(PANE4, { "tab_hidden" }, "tab_hidden") } },
      { id = SCREEN_OTHER, workspace_id = WS_OTHER, index = 0, focused = false,
        layout = { active_pane_id = PANE5, zoomed_pane_id = nil,
          root = leaf(PANE5, { "tab_inactive" }, "tab_inactive") } },
    },
    panes = {
      { id = PANE1, screen_id = SCREEN1, focused = false, zoomed = false },
      { id = PANE2, screen_id = SCREEN1, focused = false, zoomed = false },
      { id = PANE3, screen_id = SCREEN1, focused = false, zoomed = false },
      { id = PANE4, screen_id = SCREEN_HIDDEN, focused = false, zoomed = false },
      { id = PANE5, screen_id = SCREEN_OTHER, focused = false, zoomed = false },
    },
    tabs = {
      { id = "tab_self", index = 0, pane_id = PANE1, content_id = ids.self,
        content_kind = "terminal", name = "Neovim", focused = true },
      { id = "tab_browser", index = 0, pane_id = PANE1, content_id = ids.browser,
        content_kind = "conversation", name = "Docs", focused = false },
      { id = "tab_claude1", index = 0, pane_id = PANE2, content_id = ids.claude1,
        content_kind = "terminal", name = "Claude Code", focused = true },
      { id = "tab_unselected", index = 1, pane_id = PANE2, content_id = ids.unselected,
        content_kind = "terminal", name = "Other tab", focused = false },
      { id = "tab_claude2", index = 0, pane_id = PANE3, content_id = ids.claude2,
        content_kind = "terminal", name = "Claude Code", focused = true },
      { id = "tab_hidden", index = 0, pane_id = PANE4, content_id = ids.hidden,
        content_kind = "terminal", name = "Codex", focused = true },
      { id = "tab_inactive", index = 0, pane_id = PANE5, content_id = ids.inactive,
        content_kind = "terminal", name = "Codex", focused = true },
    },
    terminals = {
      { id = ids.self, tab_id = "tab_self", title = "Neovim" },
      { id = ids.claude1, tab_id = "tab_claude1", title = "Claude Code" },
      { id = ids.unselected, tab_id = "tab_unselected", title = "Other tab" },
      { id = ids.claude2, tab_id = "tab_claude2", title = "Claude Code" },
      { id = ids.hidden, tab_id = "tab_hidden", title = "Codex" },
      { id = ids.inactive, tab_id = "tab_inactive", title = "Codex" },
    },
  }
end

local function identify_topology()
  return {
    caller = {
      terminal_id = ids.self,
      pane = PANE1,
      screen = SCREEN1,
      tab = "tab_self",
      workspace = WS,
    },
  }
end

local function window_list_topology()
  return {
    { id = "win-1", key_window = true, visible = true, workspace = WS,
      focused_pane = PANE1, workspaces = { WS, WS_HIDDEN } },
    { id = "win-2", key_window = false, visible = true, workspace = WS_OTHER,
      focused_pane = PANE5, workspaces = { WS_OTHER } },
  }
end

local function topology(opts)
  return {
    snapshot = snapshot_topology(opts),
    identify = identify_topology(),
    windows = window_list_topology(),
  }
end

local sessions = {
  { agent = "claude", surface_id = ids.claude1, session_id = "sess-c1", status = "idle", name = "one", cwd = "/tmp/s2t-claude-cwd" },
  { agent = "claude", surface_id = ids.claude2, session_id = "sess-c2", status = "idle", name = "two" },
  { agent = "codex", surface_id = ids.hidden, session_id = "pid:100", status = "unknown" },
  { agent = "codex", surface_id = ids.inactive, session_id = "pid:101", status = "unknown" },
}

support.configure({ output = { cmux = { enabled = false } } })
local cmux = require("s2t.output.cmux")
local target = require("s2t.core.target")
local dispatch = require("s2t.output.dispatch")
target.reset()
dispatch.reset()

local function await(call, timeout)
  local done, result = false, nil
  call(function(res)
    result = res
    done = true
  end)
  support.wait(function() return done end, timeout or 3000)
  return result
end

-- 1. Parsing and filtering
local parsed = assert(cmux.parse_topology(topology()))
support.eq(#parsed.targets, 7, "all surfaces parsed")
local candidates = cmux.list_candidates(parsed)
local seen = {}
for _, c in ipairs(candidates) do seen[c.surface_id] = c end
support.truthy(not seen[ids.self], "self surface excluded")
support.truthy(not seen[ids.browser], "browser surface excluded")
support.truthy(seen[ids.claude1], "other terminal kept")
support.eq(seen[ids.hidden].visible, false, "hidden workspace surface marked hidden")
support.eq(seen[ids.hidden].hidden_reason, "workspace_hidden", "hidden workspace reason")
support.eq(seen[ids.inactive].hidden_reason, "window_inactive", "inactive window reason")
support.eq(seen[ids.unselected].hidden_reason, "surface_hidden", "unselected tab reason")

local bad_json, bad_err = cmux.parse_topology("{not json")
support.eq(bad_json, nil, "invalid json rejected")
support.eq(bad_err, "invalid_json", "invalid json error")

local dup = topology()
for _, tab in ipairs(dup.snapshot.tabs) do
  if tab.id == "tab_claude2" then
    tab.content_id = "cccc0001-ffff-4fff-8fff-000000000099"
  end
end
local dup_parsed, dup_err = cmux.parse_topology(dup)
support.eq(dup_parsed, nil, "duplicate short id rejected")
support.eq(dup_err, "duplicate_short_id", "duplicate short id error")

-- 2. Candidate list with fixed sessions
local cand_res = await(function(cb)
  target.list_candidates({ parsed = parsed, sessions = sessions, force = true }, cb)
end)
support.truthy(cand_res.ok, "list candidates ok")
support.eq(#cand_res.candidates, 4, "only live agent terminals listed")
local labels_set, label_count, found_hidden = {}, 0, false
for _, c in ipairs(cand_res.candidates) do
  label_count = label_count + 1
  labels_set[c.label] = true
  support.truthy(c.surface_id ~= ids.self and c.surface_id ~= ids.browser, "self/browser filtered")
  if c.surface_id == ids.hidden then
    found_hidden = true
    support.eq(c.visible, false, "hidden candidate still selectable")
    support.eq(c.reason, "workspace_hidden", "hidden candidate reason")
    support.truthy(c.label:find("Hidden Workspace", 1, true), "label has workspace")
    support.truthy(c.label:find("dddd0001", 1, true), "label has short id")
  end
end
support.eq(vim.tbl_count(labels_set), label_count, "same-name targets have distinct labels")
local c1_has_cwd = false
for _, c in ipairs(cand_res.candidates) do
  if c.surface_id == ids.claude1 then
    support.eq(c.cwd, "/tmp/s2t-claude-cwd", "cmux candidate carries Claude working directory")
    c1_has_cwd = true
  end
end
support.truthy(c1_has_cwd, "claude1 candidate was listed with cwd")
support.truthy(found_hidden, "hidden target present for explicit selection")

-- 2b. Context scope: same cmux workspace or exact same directory; unknown cwd
-- stays fail-open, bound out-of-scope target stays visible, "all" disables.
local scope_sessions = {
  { agent = "claude", surface_id = ids.claude1, session_id = "sess-c1", status = "idle",
    name = "one", cwd = "/tmp/s2t-scope/other" },
  { agent = "claude", surface_id = ids.claude2, session_id = "sess-c2", status = "idle",
    name = "two", cwd = "/tmp/s2t-scope/current/sub" },
  { agent = "codex", surface_id = ids.hidden, session_id = "pid:100", status = "unknown",
    cwd = "/tmp/s2t-scope/current/sub" },
  { agent = "codex", surface_id = ids.inactive, session_id = "pid:101", status = "unknown",
    cwd = "/tmp/s2t-scope/current" },
}
local scope_ctx = { parsed = parsed, sessions = scope_sessions, force = true,
  current_cwd = "/tmp/s2t-scope/current" }
local scoped_res = await(function(cb)
  target.list_candidates(scope_ctx, cb)
end)
support.eq(scoped_res.ok, true, "scoped cmux list ok")
support.eq(#scoped_res.candidates, 3, "same workspace or same directory candidates kept")
local scoped_ids = {}
for _, c in ipairs(scoped_res.candidates) do scoped_ids[c.surface_id] = c end
support.truthy(scoped_ids[ids.claude1] ~= nil, "same-workspace target kept despite different cwd")
support.truthy(scoped_ids[ids.inactive] ~= nil, "different-workspace same-directory target kept")
support.eq(scoped_ids[ids.hidden], nil, "different workspace and subdirectory target filtered")
support.eq(scoped_res.scope_hidden_count, 1, "out-of-scope cmux target counted")

local all_res = await(function(cb)
  target.list_candidates(vim.tbl_extend("force", scope_ctx, { target_scope = "all" }), cb)
end)
support.eq(#all_res.candidates, 4, "target_scope=all returns every cmux candidate")
support.eq(all_res.scope_hidden_count, 0, "target_scope=all hides nothing")

local hidden_candidate = nil
for _, c in ipairs(all_res.candidates) do
  if c.surface_id == ids.hidden then hidden_candidate = c end
end
assert(hidden_candidate, "hidden candidate present in all-mode result")
local pinned_res = await(function(cb)
  target.list_candidates(vim.tbl_extend("force", scope_ctx, { binding = hidden_candidate }), cb)
end)
local pinned = nil
for _, c in ipairs(pinned_res.candidates) do
  if c.surface_id == ids.hidden then pinned = c end
end
support.truthy(pinned ~= nil, "bound out-of-scope target pinned into scoped list")
support.eq(pinned.out_of_scope, true, "pinned out-of-scope target marked")
support.eq(pinned_res.scope_hidden_count, 0, "pinned bound target not counted as hidden")

support.configure({ output = { target_scope = "all" } })
local cfg_all_res = await(function(cb)
  target.list_candidates({ parsed = parsed, sessions = scope_sessions, force = true,
    current_cwd = "/tmp/s2t-scope/current" }, cb)
end)
support.eq(#cfg_all_res.candidates, 4, "output.target_scope=all config disables scope filter")
support.configure({ output = { target_scope = "context" } })

local fallback_topo = topology()
fallback_topo.identify = { caller = { terminal_id = ids.self } }
local fallback_parsed = assert(cmux.parse_topology(fallback_topo))
support.eq(fallback_parsed.caller_workspace_id, WS,
  "caller workspace derived from caller surface when identify omits workspace id")

local function candidate_for(surface_id)
  local res = await(function(cb)
    target.list_candidates({ parsed = parsed, sessions = sessions, force = true }, cb)
  end)
  for _, c in ipairs(res.candidates or {}) do
    if c.surface_id == surface_id then return c end
  end
  error("candidate not found: " .. surface_id)
end

-- 3. Per-tab bindings survive reorder and closing another tab
support.configure({ output = { cmux = { enabled = true, cli = support.root .. "/missing-cmux-cli", dispatch_timeout_ms = 3000 } } })
target.reset()
local c1 = candidate_for(ids.claude1)
local c2 = candidate_for(ids.claude2)
local c3 = candidate_for(ids.hidden)
local tab1 = vim.api.nvim_get_current_tabpage()
vim.cmd("tabnew")
local tab2 = vim.api.nvim_get_current_tabpage()
vim.cmd("tabnew")
local tab3 = vim.api.nvim_get_current_tabpage()
require("s2t.init").setup_autocmds()

assert(target.bind(tab1, c1))
assert(target.bind(tab2, c2))
assert(target.bind(tab3, c3))
vim.cmd("tabmove 0")
vim.cmd("tabmove 2")
support.eq(target.get(tab1).surface_id, ids.claude1, "tab1 binding stable after reorder")
support.eq(target.get(tab2).surface_id, ids.claude2, "tab2 binding stable after reorder")
support.eq(target.get(tab3).surface_id, ids.hidden, "tab3 binding stable after reorder")

local snap = assert(target.snapshot(tab1))
support.truthy(snap.auth_id ~= nil, "snapshot has auth id")
support.truthy(target.is_authorized(tab1, snap.auth_id), "snapshot authorized")

vim.api.nvim_set_current_tabpage(tab2)
vim.cmd("tabclose")
support.wait(function() return target.get(tab2) == nil end, 1500)
support.eq(target.get(tab1).surface_id, ids.claude1, "tab1 binding unchanged after closing tab2")
support.eq(target.get(tab3).surface_id, ids.hidden, "tab3 binding unchanged after closing tab2")

target.clear(tab1)
support.eq(target.get(tab1), nil, "clear removes binding")
support.eq(target.is_authorized(tab1, snap.auth_id), false, "clear revokes unsubmitted auth")
support.eq(target.get(tab3).surface_id, ids.hidden, "other tab binding untouched by clear")

-- 4. Refresh semantics
target.reset()
local tab = vim.api.nvim_get_current_tabpage()
local bound = assert(target.bind(tab, c1))
local version_before = bound.version

local renamed_res = await(function(cb)
  target.refresh(tab, { parsed = assert(cmux.parse_topology(topology({ workspace_title = "S2T Renamed" }))) }, cb)
end)
support.eq(renamed_res.status, "ok", "refresh ok")
support.eq(renamed_res.visible, true, "target visible")
support.truthy(renamed_res.label:find("S2T Renamed", 1, true), "label refreshed after rename")
support.truthy(target.get(tab).label:find("S2T Renamed", 1, true), "stored label refreshed")
support.eq(target.get(tab).version, version_before, "rename does not change identity version")

assert(target.bind(tab, c3))
local hidden_parsed = assert(cmux.parse_topology(topology()))
local hidden_res = await(function(cb)
  target.refresh(tab, { parsed = hidden_parsed }, cb)
end)
support.eq(hidden_res.status, "hidden", "hidden status")
support.eq(hidden_res.reason, "workspace_hidden", "hidden reason")
support.eq(hidden_res.visible, false, "hidden not visible")

-- Moved target: same surface UUID now lives in another workspace.
local bound_before_move = target.get(tab)
local moved = topology()
for _, tab in ipairs(moved.snapshot.tabs) do
  if tab.id == "tab_hidden" then
    tab.content_id = "dddd0009-0000-4000-8000-000000000009"
  elseif tab.id == "tab_claude2" then
    tab.content_id = c3.surface_id
  end
end
local moved_res = await(function(cb)
  target.refresh(tab, { parsed = assert(cmux.parse_topology(moved)) }, cb)
end)
support.eq(moved_res.status, "identity_changed", "moved target identity_changed")
support.eq(moved_res.reason, "workspace_changed", "moved target reason")
local after_move = target.get(tab)
support.eq(after_move.workspace_id, c3.workspace_id, "binding workspace not implicitly rebound")
support.eq(after_move.version, bound_before_move.version, "binding version unchanged")

-- Missing target stays unchanged.
local missing_topology = topology()
for i = #missing_topology.snapshot.tabs, 1, -1 do
  if missing_topology.snapshot.tabs[i].id == "tab_hidden" then
    table.remove(missing_topology.snapshot.tabs, i)
  end
end
local missing_res = await(function(cb)
  target.refresh(tab, { parsed = assert(cmux.parse_topology(missing_topology)) }, cb)
end)
support.eq(missing_res.status, "missing", "missing target status")
support.eq(missing_res.reason, "target_missing", "missing target reason")
support.eq(target.get(tab).surface_id, c3.surface_id, "missing target not rebound")

-- Invalid JSON and duplicate short ids keep the binding unchanged.
local before_err = target.get(tab)
local bad_res = await(function(cb)
  target.refresh(tab, { topology_json = "{broken" }, cb)
end)
support.eq(bad_res.status, "error", "invalid topology error status")
support.eq(bad_res.reason, "invalid_json", "invalid topology error reason")
support.eq(target.get(tab).surface_id, before_err.surface_id, "invalid json did not rebind")

local dup_res = await(function(cb)
  target.refresh(tab, { topology_json = vim.json.encode(dup) }, cb)
end)
support.eq(dup_res.status, "error", "duplicate topology error status")
support.eq(dup_res.reason, "duplicate_short_id", "duplicate topology error reason")
support.eq(target.get(tab).surface_id, before_err.surface_id, "duplicate did not rebind")

-- Fixture CLI: socket refused, preview flash, flash failure, hidden no flash.
local fixture_cli = vim.fn.fnamemodify("tests/fixtures/cmux.lua", ":p")
local log_path = support.root .. "/cmux-cli.log"
local function set_fixture(wrapper)
  wrapper = wrapper or topology()
  vim.env.S2T_CMUX_FIXTURE_TOPOLOGY = vim.json.encode(wrapper.snapshot)
  vim.env.S2T_CMUX_FIXTURE_IDENTIFY = vim.json.encode(wrapper.identify)
  vim.env.S2T_CMUX_FIXTURE_WINDOW_LIST = vim.json.encode(wrapper.windows)
end
vim.env.S2T_CMUX_FIXTURE_LOG = log_path
set_fixture()
vim.env.S2T_CMUX_FIXTURE_SNAPSHOT_EXIT = ""
vim.env.S2T_CMUX_FIXTURE_IDENTIFY_EXIT = ""
vim.env.S2T_CMUX_FIXTURE_WINDOW_LIST_EXIT = ""
vim.env.S2T_CMUX_FIXTURE_WORKSPACE_LIST_EXIT = ""
vim.env.S2T_CMUX_FIXTURE_FLASH_FAIL = ""
local function reset_log() vim.fn.delete(log_path) end
local function read_log()
  local out = {}
  for line in (support.read_file(log_path) or ""):gmatch("[^\n]+") do
    table.insert(out, vim.json.decode(line))
  end
  return out
end

vim.env.S2T_CMUX_FIXTURE_SNAPSHOT_EXIT = "7"
local refused_res = await(function(cb)
  target.refresh(tab, { force = true, cli = fixture_cli }, cb)
end, 5000)
support.eq(refused_res.status, "error", "socket refused status error")
support.eq(refused_res.reason, "socket_refused", "socket refused reason")
vim.env.S2T_CMUX_FIXTURE_SNAPSHOT_EXIT = ""

reset_log()
local preview_result = await(function(cb)
  target.preview(c1, { force = true, cli = fixture_cli, flash = true }, cb)
end, 5000)
support.eq(preview_result.status, "ok", "preview visible ok")
support.eq(preview_result.visible, true, "preview visible")
support.eq(preview_result.flashed, true, "preview flashed")
local calls = read_log()
local saw_snapshot, saw_flash = false, false
for _, call in ipairs(calls) do
  local joined = table.concat(call.args, " ")
  if joined:find("session current snapshot", 1, true) then saw_snapshot = true end
  if joined:find("action run triggerFlash", 1, true) then
    saw_flash = true
    support.truthy(joined:find(c1.pane_id, 1, true) ~= nil,
      "flash targets bound pane id")
  end
  support.truthy(not joined:find("tree", 1, true)
    and not joined:find("trigger-flash", 1, true)
    and not joined:find("id-format", 1, true)
    and not joined:find("focus-", 1, true)
    and not joined:find("select-workspace", 1, true),
    "no legacy or focus-changing cmux command")
end
support.truthy(saw_snapshot and saw_flash, "fixture saw snapshot and targeted flash")

reset_log()
vim.env.S2T_CMUX_FIXTURE_FLASH_FAIL = "1"
local flash_fail_result = await(function(cb)
  target.preview(c1, { force = true, cli = fixture_cli, flash = true }, cb)
end, 5000)
support.eq(flash_fail_result.flashed, false, "flash failure detected")
support.eq(flash_fail_result.flash_failed, true, "flash_failed flag set")
vim.env.S2T_CMUX_FIXTURE_FLASH_FAIL = ""

reset_log()
local hidden_preview = await(function(cb)
  target.preview(c3, { force = true, cli = fixture_cli, flash = true }, cb)
end, 5000)
support.eq(hidden_preview.status, "hidden", "hidden preview status")
support.eq(hidden_preview.flashed, false, "hidden target not flashed")
for _, call in ipairs(read_log()) do
  local joined = table.concat(call.args, " ")
  support.truthy(not joined:find("triggerFlash", 1, true)
    and not joined:find("trigger-flash", 1, true),
    "hidden target produced no flash command")
end

-- 5. Disabled config never invokes cmux CLI.
support.configure({ output = { cmux = { enabled = false, cli = fixture_cli, dispatch_timeout_ms = 3000 } } })
reset_log()
support.eq(target.snapshot(tab), nil, "disabled snapshot nil")
local disabled_list = await(function(cb)
  target.list_candidates({}, cb)
end)
support.eq(disabled_list.ok, false, "disabled list_candidates refused")
support.eq(disabled_list.error, "disabled", "disabled list error")
local disabled_preview = await(function(cb)
  target.preview(c1, {}, cb)
end)
support.eq(disabled_preview.status, "error", "disabled preview error")
support.eq(disabled_preview.error, "disabled", "disabled preview reason")
support.eq(support.read_file(log_path), nil, "disabled config produced zero cmux CLI invocations")

-- 6. Delivery readiness enrichment (disabled/unconfigured/hub/registered/stale/hidden/connected).
support.configure({
  output = {
    cmux = {
      enabled = true,
      cli = support.root .. "/missing-cmux-cli",
      dispatch_timeout_ms = 3000,
      claude_receiver = { state_file = support.root .. "/missing-receiver-state.json" },
    },
  },
})
local function list_with_receiver(inspect_fixture)
  return await(function(cb)
    target.list_candidates({
      parsed = parsed, sessions = sessions, force = true,
      receiver_inspect = inspect_fixture,
    }, cb)
  end)
end
local function candidates_by_id(res)
  local map = {}
  for _, c in ipairs(res.candidates or {}) do map[c.surface_id] = c end
  return map
end
local ws_c1 = c1.workspace_id
local ws_c2 = c2.workspace_id
local ws_hidden = c3.workspace_id
local live_inspect = {
  status = "verified",
  sessions = {
    { session_id = "sess-c1", surface_id = ids.claude1, workspace_id = ws_c1, live = true,
      waiting = true, last_poll_age_ms = 12 },
    { session_id = "sess-c2", surface_id = ids.claude2, workspace_id = ws_c2, live = false,
      waiting = false, last_poll_age_ms = 42000 },
    { session_id = "pid:100", surface_id = ids.hidden, workspace_id = ws_hidden, live = true,
      waiting = true, last_poll_age_ms = 5 },
  },
}
local enriched = candidates_by_id(list_with_receiver(live_inspect))
support.eq(enriched[ids.claude1].receiver_status, "connected", "registered live session connected")
support.eq(enriched[ids.claude1].receiver_ready, true, "connected receiver ready")
support.eq(enriched[ids.claude1].delivery_status, "connected", "visible connected delivery ready")
support.eq(enriched[ids.claude1].delivery_reason, "ok", "connected reason ok")
support.eq(enriched[ids.claude2].receiver_status, "identity_stale", "stale record classified identity stale")
support.eq(enriched[ids.claude2].receiver_reason, "session_not_live", "stale reason")
support.truthy(type(enriched[ids.claude2].receiver_next_step) == "string"
  and enriched[ids.claude2].receiver_next_step ~= "", "stale next step present")
support.eq(enriched[ids.claude2].receiver_ready, false, "stale not ready")
support.eq(enriched[ids.hidden].receiver_status, "connected", "hidden connected receiver status independent")
support.eq(enriched[ids.hidden].delivery_status, "hidden", "hidden visibility blocks delivery display")
support.eq(enriched[ids.hidden].delivery_reason, "workspace_hidden", "hidden display reason")
support.eq(enriched[ids.inactive].receiver_status, "unregistered", "unregistered candidate kept in list")
support.truthy(enriched[ids.inactive] ~= nil, "unavailable row retained for troubleshooting")
support.truthy(type(enriched[ids.inactive].receiver_next_step) == "string"
  and enriched[ids.inactive].receiver_next_step ~= "", "unregistered next step present")
-- Receiver sessions without a matching cmux surface (empty or unknown surface_id)
-- must be skipped without aborting candidate listing.
local unmatched_sessions = candidates_by_id(list_with_receiver({
  status = "verified",
  sessions = {
    { session_id = "sess-c1", surface_id = ids.claude1, workspace_id = ws_c1, live = true },
    { session_id = "empty-surface", surface_id = "", workspace_id = "", agent = "claude", live = true },
    { session_id = "missing-surface", surface_id = "ffffffff-0000-4000-8000-000000000099",
      workspace_id = ws_c1, agent = "omp", live = true },
  },
}))
support.truthy(unmatched_sessions[ids.claude1] ~= nil,
  "unmatched receiver sessions skipped without breaking candidate listing")
support.eq(unmatched_sessions[ids.claude1].session_id, "sess-c1",
  "matched session still applied after skipping unmatched rows")
-- Replaced session on the same surface classifies as identity_stale/session_replaced.
local replaced = candidates_by_id(list_with_receiver({
  status = "verified",
  sessions = {
    { session_id = "sess-replaced", surface_id = ids.claude1, workspace_id = ws_c1, live = true },
  },
}))
support.eq(replaced[ids.claude1].receiver_status, "identity_stale", "replaced session stale")
support.eq(replaced[ids.claude1].receiver_reason, "session_replaced", "replaced session reason")
-- Global receiver states flow to each candidate with visible reason/next step.
local disabled_rc = candidates_by_id(list_with_receiver({ status = "disabled", reason = "disabled" }))
support.eq(disabled_rc[ids.claude1].delivery_status, "disabled", "disabled receiver shown on candidate")
support.truthy(type(disabled_rc[ids.claude1].delivery_next_step) == "string"
  and disabled_rc[ids.claude1].delivery_next_step ~= "", "disabled next step")
local unreachable_rc = candidates_by_id(list_with_receiver({
  status = "hub_unavailable", reason = "hub_unavailable",
  next_step = "自动启动提示",
}))
support.eq(unreachable_rc[ids.claude1].receiver_status, "hub_unavailable", "hub unavailable readiness")
support.eq(unreachable_rc[ids.claude1].receiver_next_step, "自动启动提示", "custom next step propagated")
-- Function-form injection is supported as well.
local fn_res = candidates_by_id(list_with_receiver(function(cb)
  cb({ status = "verified", sessions = {} })
end))
support.eq(fn_res[ids.claude1].receiver_status, "unregistered", "function receiver injector works")

-- 7. Out-of-order refresh results cannot overwrite current binding/labels.
req = nil
support.configure({
  output = { cmux = { enabled = true, cli = support.root .. "/missing-cmux-cli", dispatch_timeout_ms = 3000 } },
})
target.reset()
local rtab = vim.api.nvim_get_current_tabpage()
local rbound = assert(target.bind(rtab, c1))
local old_cb, new_cb = nil, nil
local old_res, new_res = nil, nil
target.refresh(rtab, {
  fetch = function(o, cb) old_cb = cb; return nil end,
}, function(res) old_res = res end)
target.refresh(rtab, {
  fetch = function(o, cb) new_cb = cb; return nil end,
}, function(res) new_res = res end)
assert(old_cb and new_cb, "refresh callbacks captured")
new_cb({ ok = true, parsed = assert(cmux.parse_topology(topology({ workspace_title = "S2T New Name" }))) })
support.wait(function() return new_res ~= nil end, 1000)
support.truthy(target.get(rtab).label:find("S2T New Name", 1, true), "newest refresh applies")
old_cb({ ok = true, parsed = assert(cmux.parse_topology(topology({ workspace_title = "S2T Stale Old" }))) })
support.wait(function() return old_res ~= nil end, 1000)
support.eq(old_res.stale, true, "older refresh marked stale")
support.truthy(target.get(rtab).label:find("S2T New Name", 1, true), "stale refresh did not overwrite label")
support.truthy(not target.get(rtab).label:find("S2T Stale Old", 1, true), "stale label absent")
support.eq(target.get(rtab).version, rbound.version, "stale refresh did not change binding version")
-- Rebind while refresh in flight: old callback cannot mutate new binding.
local rebind_cb, rebind_res = nil, nil
target.refresh(rtab, { fetch = function(o, cb) rebind_cb = cb; return nil end },
  function(res) rebind_res = res end)
local new_bind = assert(target.bind(rtab, c2))
rebind_cb({ ok = true, parsed = assert(cmux.parse_topology(topology({ workspace_title = "S2T Ghost" }))) })
support.wait(function() return rebind_res ~= nil end, 1000)
support.eq(rebind_res.stale, true, "rebind-interrupted refresh stale")
support.eq(target.get(rtab).surface_id, ids.claude2, "binding stayed on rebound target")
support.eq(target.get(rtab).version, new_bind.version, "rebind version preserved")
support.truthy(not target.get(rtab).label:find("S2T Ghost", 1, true), "ghost label not applied")
-- Clear tab while refresh in flight: no resurrection or mutation.
local clear_cb, clear_res = nil, nil
target.refresh(rtab, { fetch = function(o, cb) clear_cb = cb; return nil end },
  function(res) clear_res = res end)
target.clear(rtab)
clear_cb({ ok = true, parsed = assert(cmux.parse_topology(topology())) })
support.wait(function() return clear_res ~= nil end, 1000)
support.eq(clear_res.bound, false, "cleared refresh reports unbound")
support.eq(target.get(rtab), nil, "cleared binding not resurrected")

-- 8. Explicit commands and Doctor stay visible with ui.notify=false; diagnostics
-- are read-only, never start a service, and contain no sensitive fields.
local echo_calls = {}
local orig_echo = vim.api.nvim_echo
vim.api.nvim_echo = function(chunks, history, opts)
  local text = ""
  for _, c in ipairs(chunks or {}) do text = text .. tostring(c[1] or "") end
  table.insert(echo_calls, { text = text, history = history, opts = opts })
end
local function run_command_visible(cmd)
  echo_calls = {}
  vim.cmd(cmd)
  vim.wait(4000, function() return #echo_calls > 0 end, 10)
  local joined = {}
  for _, c in ipairs(echo_calls) do table.insert(joined, c.text) end
  return table.concat(joined, "\n"), echo_calls
end
local ok_cmds, cmds_err = xpcall(function()
  support.configure({ ui = { notify = false }, output = { cmux = { enabled = false, dispatch_timeout_ms = 300 } } })
  require("s2t.commands").register()
  local target_out, target_calls = run_command_visible("S2TTarget")
  support.truthy(target_out:find("disabled", 1, true) ~= nil, "S2TTarget visible despite ui.notify=false")
  support.truthy(#target_calls >= 1 and target_calls[1].history == true, "S2TTarget uses visible history echo")
  local clear_out = run_command_visible("S2TTargetClear")
  support.truthy(clear_out:find("disabled", 1, true) ~= nil, "S2TTargetClear visible despite ui.notify=false")

  -- Bound target info with injected receiver status stays visible under ui.notify=false.
  support.configure({
    ui = { notify = false },
    output = {
      cmux = {
        enabled = true,
        cli = support.root .. "/missing-cmux-cli",
        dispatch_timeout_ms = 300,
        claude_receiver = { state_file = support.root .. "/missing-receiver-state.json" },
      },
    },
  })
  target.reset()
  local itab = vim.api.nvim_get_current_tabpage()
  assert(target.bind(itab, c1))
  local info_cmd_out = run_command_visible("S2TTargetInfo")
  support.truthy(info_cmd_out:find("S2T 目标信息", 1, true) ~= nil,
    "S2TTargetInfo command visible despite ui.notify=false")
  support.truthy(info_cmd_out:find("接收状态", 1, true) ~= nil,
    "S2TTargetInfo command reports receiver status")
  support.truthy(info_cmd_out:find("下一步", 1, true) ~= nil,
    "S2TTargetInfo command reports next step")
  echo_calls = {}
  require("s2t.ui.fzf.targets").info(itab, {
    no_refresh = true,
    receiver_inspect = { status = "verified", sessions = {
      { session_id = "sess-c1", surface_id = ids.claude1, workspace_id = ws_c1, live = true },
    } },
  })
  vim.wait(3000, function() return #echo_calls > 0 end, 10)
  local info_joined = ""
  for _, c in ipairs(echo_calls) do info_joined = info_joined .. c.text .. "\n" end
  support.truthy(info_joined:find("S2T 目标信息", 1, true) ~= nil, "target info report visible")
  support.truthy(info_joined:find("已连接", 1, true) ~= nil, "target info shows connected receiver status")
  support.truthy(info_joined:find("下一步", 1, true) ~= nil, "target info shows next step")

  -- Doctor with a valid but unreachable state: visible, read-only, no auto-start, no secrets.
  local secret_control = "CTRL-SECRET-DOCTOR-TOKEN-DO-NOT-PRINT"
  local secret_bootstrap = "BOOT-SECRET-DOCTOR-TOKEN-DO-NOT-PRINT"
  local closed_port = 49898
  local doctor_state = support.root .. "/doctor-state.json"
  support.write_file(doctor_state, vim.json.encode({
    protocol = 2,
    instance_id = "doctor-instance",
    port = closed_port,
    url = "http://127.0.0.1:" .. tostring(closed_port),
    bootstrap_token = secret_bootstrap,
    control_token = secret_control,
  }))
  require("s2t.util.fs").chmod(doctor_state, 384)
  support.configure({
    ui = { notify = false },
    output = {
      cmux = {
        enabled = true,
        cli = support.root .. "/missing-cmux-cli",
        dispatch_timeout_ms = 300,
        claude_receiver = { state_file = doctor_state, auto_start = true },
      },
    },
  })
  local doctor_out, doctor_calls = run_command_visible("S2TDoctor")
  support.truthy(doctor_out:find("S2T.nvim Doctor", 1, true) ~= nil, "Doctor report visible with ui.notify=false")
  support.truthy(doctor_out:find("接收端状态", 1, true) ~= nil, "Doctor shows receiver state")
  support.truthy(doctor_out:find("下一步", 1, true) ~= nil, "Doctor shows next step")
  support.truthy(doctor_out:find("tmux 集成", 1, true) ~= nil, "Doctor shows tmux provider state")
  support.truthy(doctor_out:find("Hub 能力", 1, true) ~= nil, "Doctor shows hub capability/tmux support")
  support.truthy(doctor_out:find(secret_control, 1, true) == nil, "Doctor does not print control secret")
  support.truthy(doctor_out:find(secret_bootstrap, 1, true) == nil, "Doctor does not print bootstrap secret")
  support.truthy(#doctor_calls >= 1 and doctor_calls[1].history == true, "Doctor output visible in messages")
  support.truthy(vim.fn.filereadable(doctor_state .. ".runtime.json") == 0, "Doctor did not start a hub")
  local probe = dofile("tests/support.lua")
  support.truthy(vim.fn.filereadable(doctor_state .. ".runtime.json") == 0, "read-only diagnostics left no runtime file")
end, debug.traceback)
vim.api.nvim_echo = orig_echo
if not ok_cmds then error(cmds_err) end
target.reset()
support.configure({
  ui = { notify = true },
  output = {
    cmux = {
      enabled = false,
      dispatch_timeout_ms = 300,
      claude_receiver = { state_file = support.root .. "/missing-receiver-state.json" },
    },
  },
})

-- 9. :S2TTarget starts the receiver on first use before inspecting/listing targets,
-- and still opens the selector with a visible warning when startup fails.
local receiver_manager = require("s2t.output.receiver_manager")
local orig_ensure_ready = receiver_manager.ensure_ready
local orig_list_candidates = target.list_candidates
local had_fzf = package.loaded["fzf-lua"]
local order = {}
receiver_manager.ensure_ready = function(opts, cb)
  if type(opts) == "function" then cb = opts end
  table.insert(order, "ensure")
  vim.schedule(function() cb({ ok = true, verified = true }) end)
end
target.list_candidates = function(opts, cb)
  table.insert(order, "list")
  vim.schedule(function() cb({ ok = true, candidates = { c1 } }) end)
end
package.loaded["fzf-lua"] = { fzf_exec = function(_, _) table.insert(order, "fzf") end }
support.configure({ output = { cmux = { enabled = true, dispatch_timeout_ms = 300 } } })
require("s2t.ui.fzf.targets").show()
support.wait(function() return #order >= 3 end, 1500)
support.eq(order[1], "ensure", "selector ensures receiver ready before listing")
support.eq(order[2], "list", "selector lists candidates after ensure_ready")
support.eq(order[3], "fzf", "selector opens fzf after receiver startup")
local failure_echoed = false
local orig_capture_echo = vim.api.nvim_echo
vim.api.nvim_echo = function(chunks, history, opts)
  local text = ""
  for _, c in ipairs(chunks or {}) do text = text .. tostring(c[1] or "") end
  if text:find("接收端未就绪", 1, true) then failure_echoed = true end
end
order = {}
receiver_manager.ensure_ready = function(opts, cb)
  if type(opts) == "function" then cb = opts end
  table.insert(order, "ensure_fail")
  vim.schedule(function()
    cb({ ok = false, error = "hub_unavailable", reason = "connect_failed", message = "测试下一步" })
  end)
end
require("s2t.ui.fzf.targets").show()
support.wait(function() return #order >= 3 end, 1500)
vim.api.nvim_echo = orig_capture_echo
support.truthy(failure_echoed, "selector startup failure shows visible warning")
support.eq(order[2], "list", "selector still lists candidates after startup failure")
support.eq(order[3], "fzf", "selector still opens fzf after startup failure")
receiver_manager.ensure_ready = orig_ensure_ready
target.list_candidates = orig_list_candidates
package.loaded["fzf-lua"] = had_fzf
target.reset()

-- 10. Hub-registered Pi/OMP merge, action gating, and pre-send revalidation.
support.configure({
  output = {
    cmux = {
      enabled = true,
      cli = support.root .. "/missing-cmux-cli",
      dispatch_timeout_ms = 3000,
      claude_receiver = { state_file = support.root .. "/missing-receiver-state.json" },
    },
  },
})
local local_claude_sessions = {
  { agent = "claude", surface_id = ids.claude1, session_id = "sess-c1", status = "idle" },
  { agent = "claude", surface_id = ids.claude2, session_id = "sess-c2", status = "idle" },
}
local multi_caps = { "signed_auth", "long_poll", "drain", "challenge", "multi_agent_v1" }
local hub_pi_session = {
  session_id = "native-pi-1", surface_id = ids.hidden, workspace_id = ws_hidden,
  agent = "pi", generation = 9, actions = { "fill", "submit" }, live = true,
  capability_reason = nil,
}
local merged = candidates_by_id(await(function(cb)
  target.list_candidates({
    parsed = parsed, sessions = local_claude_sessions, force = true,
    receiver_inspect = {
      status = "verified", capabilities = multi_caps,
      sessions = { hub_pi_session },
    },
  }, cb)
end))
support.truthy(merged[ids.hidden] ~= nil, "hub-registered pi target merged into candidates")
support.eq(merged[ids.hidden].agent, "pi", "merged candidate agent from hub")
support.eq(merged[ids.hidden].session_id, "native-pi-1", "merged candidate native session id")
support.eq(merged[ids.hidden].generation, 9, "merged candidate generation")
support.eq(merged[ids.hidden].session_status, nil,
  "hub-only candidate without hub status does not fabricate session_status")
support.eq(merged[ids.hidden].receiver_status, "connected", "merged pi target connected")
support.eq(merged[ids.hidden].actions.fill, true, "merged pi fill action")
support.eq(merged[ids.hidden].actions.submit, true, "merged pi submit action")
support.eq(merged[ids.hidden].delivery_status, "hidden", "hidden merged target still blocked for delivery")

-- Capability-blocked session is not connected and carries reason/actions false.
local function list_hub_only(inspect_fixture)
  return candidates_by_id(await(function(cb)
    target.list_candidates({
      parsed = parsed, sessions = local_claude_sessions, force = true,
      receiver_inspect = inspect_fixture,
    }, cb)
  end))
end
local blocked = list_hub_only({
  status = "verified", capabilities = multi_caps,
  sessions = {
    { session_id = "native-pi-blocked", surface_id = ids.hidden, workspace_id = ws_hidden,
      agent = "pi", generation = 3, actions = {}, capability_reason = "extension_version_unverified",
      live = true },
  },
})
support.eq(blocked[ids.hidden].receiver_status, "capability_blocked", "verified pi with no actions blocked")
support.eq(blocked[ids.hidden].receiver_ready, false, "capability_blocked not ready")
support.eq(blocked[ids.hidden].actions.fill, false, "blocked fill false")
support.eq(blocked[ids.hidden].capability_reason, "extension_version_unverified", "blocked reason preserved")
support.truthy(tostring(blocked[ids.hidden].delivery_reason):find("unverified", 1, true) ~= nil,
  "blocked delivery reason exposes capability reason")
-- Old/Claude-only hub (no multi_agent capability) cannot open Pi actions.
local no_cap = list_hub_only({
  status = "verified", capabilities = { "signed_auth", "long_poll", "drain", "challenge" },
  sessions = {
    { session_id = "native-pi-oldhub", surface_id = ids.hidden, workspace_id = ws_hidden,
      agent = "pi", generation = 3, actions = { "fill", "submit" }, live = true },
  },
})
support.eq(no_cap[ids.hidden].receiver_status, "capability_blocked", "old hub blocks non-claude actions")
support.eq(no_cap[ids.hidden].capability_reason, "hub_multi_agent_unsupported", "old hub reason")

-- Revalidate success/identity change/hidden using frozen snapshot + fresh inspect.
local snap_pi = {
  surface_id = ids.claude1, workspace_id = ws_c1, session_id = "native-pi-1",
  agent = "pi", generation = 9, version = 1, label = "S2T.nvim · Claude Code · cccc0001",
}
local function revalidate_with(inspect_fixture, snapshot_override)
  return await(function(cb)
    target.revalidate(snapshot_override or snap_pi, {
      preview_opts = { parsed = parsed, flash = false },
      receiver_inspect = inspect_fixture,
    }, cb)
  end)
end
local ok_reval = revalidate_with({
  status = "verified", capabilities = multi_caps, sessions = {
    { session_id = "native-pi-1", surface_id = ids.claude1, workspace_id = ws_c1,
      agent = "pi", generation = 9, actions = { "fill", "submit" }, live = true },
  },
})
support.eq(ok_reval.ok, true, "revalidate ok for unchanged identity")
support.eq(ok_reval.actions.fill, true, "revalidate returns fill action")
support.eq(ok_reval.actions.submit, true, "revalidate returns submit action")
support.eq(ok_reval.generation, 9, "revalidate returns generation")
local gen_changed = revalidate_with({
  status = "verified", capabilities = multi_caps, sessions = {
    { session_id = "native-pi-1", surface_id = ids.claude1, workspace_id = ws_c1,
      agent = "pi", generation = 10, actions = { "fill", "submit" }, live = true },
  },
})
support.eq(gen_changed.ok, false, "revalidate rejects generation change")
support.eq(gen_changed.status, "identity_stale", "generation change identity_stale")
support.eq(gen_changed.reason, "generation_changed", "generation change reason")
local rm = require("s2t.output.receiver_manager")
local ready_ok = rm.readiness_for_target({
  status = "verified", capabilities = multi_caps, sessions = {
    { session_id = "native-pi-1", surface_id = ids.claude1, workspace_id = ws_c1,
      agent = "pi", generation = 9, actions = { "fill", "submit" }, live = true },
  },
}, snap_pi)
support.eq(ready_ok.status, "connected", "readiness connected for matching generation")
local ready_gen = rm.readiness_for_target({
  status = "verified", capabilities = multi_caps, sessions = {
    { session_id = "native-pi-1", surface_id = ids.claude1, workspace_id = ws_c1,
      agent = "pi", generation = 10, actions = { "fill", "submit" }, live = true },
  },
}, snap_pi)
support.eq(ready_gen.status, "identity_stale", "readiness rejects stale generation")
support.eq(ready_gen.reason, "generation_changed", "readiness generation_changed reason")
support.eq(ready_gen.receiver_ready, false, "readiness stale not sendable")
local ready_other_agent = rm.readiness_for_target({
  status = "verified", capabilities = multi_caps, sessions = {
    { session_id = "native-pi-1", surface_id = ids.claude1, workspace_id = ws_c1,
      agent = "omp", generation = 10, actions = { "fill", "submit" }, live = true },
  },
}, snap_pi)
support.truthy(ready_other_agent.status ~= "connected", "different agent not connected")
support.truthy(ready_other_agent.reason ~= "generation_changed",
  "different agent not misclassified as generation change")
local ready_dead_gen = rm.readiness_for_target({
  status = "verified", capabilities = multi_caps, sessions = {
    { session_id = "native-pi-1", surface_id = ids.claude1, workspace_id = ws_c1,
      agent = "pi", generation = 10, actions = { "fill", "submit" }, live = false },
  },
}, snap_pi)
support.eq(ready_dead_gen.status, "identity_stale", "dead stale generation stale status")
support.eq(ready_dead_gen.reason, "generation_changed", "dead stale generation reason")
local cap_blocked_reval = revalidate_with({
  status = "verified", capabilities = multi_caps, sessions = {
    { session_id = "native-pi-1", surface_id = ids.claude1, workspace_id = ws_c1,
      agent = "pi", generation = 9, actions = {}, capability_reason = "extension_version_unverified",
      live = true },
  },
})
support.eq(cap_blocked_reval.ok, false, "revalidate rejects blocked capability")
support.eq(cap_blocked_reval.status, "capability_blocked", "revalidate blocked status")
local hidden_snap = vim.deepcopy(snap_pi)
hidden_snap.surface_id = ids.hidden
hidden_snap.workspace_id = ws_hidden
local hidden_reval = revalidate_with({
  status = "verified", capabilities = multi_caps, sessions = {},
}, hidden_snap)
support.eq(hidden_reval.ok, false, "revalidate rejects hidden target")
support.eq(hidden_reval.status, "hidden", "revalidate hidden status")

-- Clean up tabs.
for _, t in ipairs({ tab3, tab1, tab2 }) do
  if vim.api.nvim_tabpage_is_valid(t) then
    pcall(vim.api.nvim_set_current_tabpage, t)
    pcall(vim.cmd, "tabclose")
  end
end
target.reset()
dispatch.reset()
print("PASS target unit suite")

-- 11. U1 provider routing matrix (five rows), CLI/hub isolation and full target identity.
local schema = require("s2t.config.schema")
local rm_mod = require("s2t.output.receiver_manager")
local function tmux_target(overrides)
  local base = {
    source = "tmux",
    location = {
      type = "tmux", pane_id = "%3", socket = "/tmp/tmux-501/default",
      server_pid = 4242, server_start = "Mon Dec 19 10:00:00 2026",
      session_id = "$1", window_id = "@2",
    },
    pane_id = "%3",
    session_id = "sess-tmux-1",
    session_title = "work",
    window_title = "claude",
    agent = "claude",
    generation = 5,
    label = "local · work · claude · %3",
  }
  return vim.tbl_extend("force", base, overrides or {})
end
local function ssh_target(host, overrides)
  local loc = {
    type = "tmux", pane_id = "%3", socket = "/tmp/tmux-1000/default",
    server_pid = 5555, server_start = "Mon Dec 19 10:01:00 2026",
    session_id = "$1", window_id = "@2",
  }
  local base = {
    source = "ssh",
    host = host,
    host_label = host,
    location = loc,
    pane_id = "%3",
    session_id = "sess-ssh-1",
    session_title = "remote",
    window_title = "claude",
    agent = "claude",
    generation = 9,
    label = host .. " · remote · claude · %3",
  }
  return vim.tbl_extend("force", base, overrides or {})
end
-- schema rejects unsafe SSH aliases and accepts safe configured hosts.
local bad_cfgs = {
  { ssh = "-oProxyCommand=x" }, { ssh = "host name" }, { ssh = "host\nname" },
  { ssh = "host;rm" }, { ssh = "" },
}
for _, bad in ipairs(bad_cfgs) do
  local errs = schema.validate_config({ output = { tmux = { enabled = true, hosts = { bad } } } })
  support.truthy(#errs > 0, "unsafe ssh alias rejected: " .. vim.inspect(bad))
end
support.eq(#schema.validate_config({ output = { tmux = { enabled = true, hosts = { { ssh = "Nuc", socket = "custom" } } } } }), 0,
  "safe tmux host config accepted")
support.eq(#schema.validate_config({ output = { target_scope = "context" } }), 0,
  "target_scope context accepted")
support.eq(#schema.validate_config({ output = { target_scope = "all" } }), 0,
  "target_scope all accepted")
support.truthy(#schema.validate_config({ output = { target_scope = "workspace" } }) > 0,
  "unknown target_scope rejected")

-- Empty map overrides must not erase map defaults (credentials/env regression),
-- while explicit list replacement still clears configured hosts.
do
  local cfg_mod = require("s2t.config")
  support.configure({
    output = { cmux = { enabled = false }, tmux = { enabled = true, hosts = { { ssh = "Nuc" } } } },
  })
  local first = cfg_mod.get()
  support.truthy(type(first.doubao) == "table" and type(first.doubao.url) == "string",
    "empty map override did not wipe doubao defaults")
  support.truthy(type(first.deepseek) == "table" and first.deepseek.base_url ~= nil,
    "empty map override did not wipe deepseek defaults")
  support.eq(#require("s2t.core.target").tmux_hosts(), 1, "hosts configured before clear")
  support.configure({ output = { tmux = { hosts = {} } } })
  support.eq(#require("s2t.core.target").tmux_hosts(), 0, "explicit empty list clears hosts")
  support.truthy(type(cfg_mod.get().doubao) == "table" and cfg_mod.get().doubao.url ~= nil,
    "list clear left unrelated map defaults intact")
end

local function configure_matrix(opts)
  support.configure({
    output = {
      cmux = { enabled = opts.cmux == true, cli = fixture_cli, dispatch_timeout_ms = 300 },
      tmux = {
        enabled = opts.tmux == true,
        local_enabled = opts.local_on ~= false,
        hosts = opts.hosts or {},
        dispatch_timeout_ms = 300,
      },
    },
  })
end

-- row 1: both disabled -> local only, no probe
configure_matrix({ cmux = false, tmux = false })
target.reset()
local p1 = target.providers()
support.eq(p1.any, false, "both disabled: no providers")
support.eq(p1.local_hub, false, "both disabled: no local hub")
support.eq(rm_mod.settings().enabled, false, "both disabled: receiver disabled")
local tab_only = vim.api.nvim_get_current_tabpage()
support.eq(target.snapshot(tab_only), nil, "both disabled: snapshot nil")

-- row 2: cmux only -> legacy behavior
configure_matrix({ cmux = true, tmux = false })
local p2 = target.providers()
support.eq(p2.cmux, true, "cmux only enabled")
support.eq(p2.tmux_local, false, "cmux only local tmux off")
support.eq(rm_mod.settings().enabled, true, "cmux only receiver enabled")
local cmux_b = assert(target.bind(tab_only, c1))
support.truthy(cmux_b.source == "cmux", "cmux binding source")
support.truthy(target.snapshot(tab_only).auth_id ~= nil, "cmux only snapshot works")

-- row 3: local tmux only -> local hub enabled, zero cmux CLI calls
configure_matrix({ cmux = false, tmux = true, local_on = true })
reset_log()
local p3 = target.providers()
support.eq(p3.cmux, false, "local tmux only: cmux off")
support.eq(p3.tmux_local, true, "local tmux only: tmux local on")
support.eq(p3.tmux_remote, false, "local tmux only: no remote")
support.eq(rm_mod.settings().enabled, true, "local tmux only: local hub enabled")
support.eq(rm_mod.settings().providers.cmux, false, "settings provider cmux off")
local tmux_b = assert(target.bind(tab_only, tmux_target()))
support.truthy(tmux_b.source == "tmux", "local tmux binding source")
support.truthy(target.snapshot(tab_only).auth_id ~= nil, "local tmux snapshot works")
local tmux_snap = target.snapshot(tab_only)
support.eq(tmux_snap.location.pane_id, "%3", "snapshot preserves pane identity")
target.clear(tab_only)
support.eq(target.is_authorized(tab_only, tmux_snap.auth_id), false, "tmux clear revokes auth")
support.eq(support.read_file(log_path), nil, "local tmux only produced zero cmux CLI calls")

-- row 4: remote only -> local hub disabled, remote target still snapshotable
configure_matrix({ cmux = false, tmux = true, local_on = false, hosts = { { ssh = "Nuc" } } })
target.reset()
local p4 = target.providers()
support.eq(p4.tmux_remote, true, "remote only: host configured")
support.eq(p4.tmux_local, false, "remote only: local tmux off")
support.eq(p4.local_hub, false, "remote only: no local hub")
support.eq(rm_mod.settings().enabled, false, "remote only: receiver disabled")
local ssh_b = assert(target.bind(tab_only, ssh_target("Nuc")))
support.eq(ssh_b.host, "Nuc", "ssh binding host")
support.truthy(target.snapshot(tab_only).auth_id ~= nil, "remote only snapshot works")
local bad_host, bad_host_err = target.bind(tab_only, ssh_target("OtherHost"))
support.eq(bad_host, nil, "unconfigured ssh host refused")
support.eq(bad_host_err, "host_not_configured", "unconfigured host reason")
local bad_alias, bad_alias_err = target.bind(tab_only, ssh_target("-oProxyCommand=x"))
support.eq(bad_alias, nil, "unsafe ssh alias refused")
support.eq(bad_alias_err, "invalid_host", "unsafe alias reason")

-- row 5: mixed cmux + local tmux + remote
configure_matrix({ cmux = true, tmux = true, local_on = true, hosts = { { ssh = "Nuc" } } })
local p5 = target.providers()
support.eq(p5.cmux and p5.tmux_local and p5.tmux_remote, true, "mixed all providers")
support.eq(rm_mod.settings().enabled, true, "mixed receiver enabled")
target.reset()
local c_tab = assert(target.bind(tab_only, c1))
support.eq(c_tab.source, "cmux", "mixed binds cmux")

-- Environment isolation: tmux hides cmux local targets; cmux hides local tmux
-- targets; SSH targets remain available in both contexts.
support.eq(target.detect_environment({}), "none", "detect environment none")
support.eq(target.detect_environment({ TMUX = "/tmp/tmux/default,1,0", TMUX_PANE = "%1" }), "tmux",
  "detect environment tmux")
support.eq(target.detect_environment({ CMUX_SURFACE_ID = "surface-1", CMUX_WORKSPACE_ID = "ws-1" }), "cmux",
  "detect environment cmux")
support.eq(target.detect_environment({ TMUX = "/tmp/tmux/default,1,0", CMUX_SURFACE_ID = "surface-1" }), "tmux",
  "tmux takes precedence when both env vars exist")
configure_matrix({ cmux = true, tmux = true, local_on = true, hosts = { { ssh = "Nuc" } } })
local saved_tmux, saved_pane, saved_cmux_surface, saved_cmux_ws =
  vim.env.TMUX, vim.env.TMUX_PANE, vim.env.CMUX_SURFACE_ID, vim.env.CMUX_WORKSPACE_ID
vim.env.TMUX = "/tmp/tmux-501/default,123,0"
vim.env.TMUX_PANE = "%1"
vim.env.CMUX_SURFACE_ID = nil
vim.env.CMUX_WORKSPACE_ID = nil
local p_tmux = target.providers()
support.eq(p_tmux.runtime, "tmux", "tmux provider runtime")
support.eq(p_tmux.cmux, false, "tmux environment hides cmux provider")
support.eq(p_tmux.tmux_local, true, "tmux environment keeps local tmux provider")
support.eq(p_tmux.tmux_remote, true, "tmux environment keeps SSH targets")
support.eq(p_tmux.local_hub, true, "tmux environment keeps local hub")
support.eq((target.provider_enabled_for(c1)), false, "cmux target refused inside tmux")
support.eq((target.provider_enabled_for(tmux_target())), true, "local tmux target enabled inside tmux")
support.eq((target.provider_enabled_for(ssh_target("Nuc"))), true, "SSH target enabled inside tmux")
support.eq(target.bind(tab_only, c1), nil, "cannot bind cmux target inside tmux")
vim.env.TMUX = nil
vim.env.TMUX_PANE = nil
vim.env.CMUX_SURFACE_ID = "surface-current"
vim.env.CMUX_WORKSPACE_ID = "workspace-current"
local p_cmux = target.providers()
support.eq(p_cmux.runtime, "cmux", "cmux provider runtime")
support.eq(p_cmux.cmux, true, "cmux environment keeps cmux provider")
support.eq(p_cmux.tmux_local, false, "cmux environment hides local tmux provider")
support.eq(p_cmux.tmux_remote, true, "cmux environment keeps SSH targets")
support.eq(p_cmux.local_hub, true, "cmux environment keeps local hub")
support.eq((target.provider_enabled_for(c1)), true, "cmux target enabled inside cmux")
support.eq((target.provider_enabled_for(tmux_target())), false, "local tmux target refused inside cmux")
support.eq((target.provider_enabled_for(ssh_target("Nuc"))), true, "SSH target enabled inside cmux")
support.eq(target.bind(tab_only, tmux_target()), nil, "cannot bind local tmux target inside cmux")
vim.env.TMUX, vim.env.TMUX_PANE, vim.env.CMUX_SURFACE_ID, vim.env.CMUX_WORKSPACE_ID =
  saved_tmux, saved_pane, saved_cmux_surface, saved_cmux_ws
target.reset()

-- 12. Two tabpages with same pane id on different hosts keep independent bindings and identities.
target.reset()
local tabA = vim.api.nvim_get_current_tabpage()
vim.cmd("tabnew")
local tabB = vim.api.nvim_get_current_tabpage()
local t_local = tmux_target({ session_id = "sess-local" })
local t_remote = ssh_target("Nuc", { session_id = "sess-remote" })
assert(target.bind(tabA, t_local))
assert(target.bind(tabB, t_remote))
local bindA, bindB = target.get(tabA), target.get(tabB)
support.eq(bindA.location.pane_id, bindB.location.pane_id, "both panes named %3")
support.truthy(target.target_identity_key(bindA) ~= target.target_identity_key(bindB),
  "complete target identity keys differ across hosts")
support.truthy(target.target_identity_key(bindA):find("sess-local", 1, true) ~= nil,
  "identity includes session")
local snapA = assert(target.snapshot(tabA))
local snapB = assert(target.snapshot(tabB))
target.clear(tabA)
support.eq(target.get(tabA), nil, "clearing tabA removes only its binding")
support.eq(target.get(tabB).session_id, "sess-remote", "tabB binding untouched")
support.eq(target.is_authorized(tabB, snapB.auth_id), true, "tabB auth preserved")
target.clear(tabB)
support.eq(target.is_authorized(tabB, snapA.auth_id), false, "tabA auth cannot authorize tabB")
vim.api.nvim_set_current_tabpage(tabA)
if #vim.api.nvim_list_tabpages() > 1 then
  vim.cmd("tabclose")
end
if vim.api.nvim_tabpage_is_valid(tabB) and #vim.api.nvim_list_tabpages() > 1 then
  vim.api.nvim_set_current_tabpage(tabB)
  vim.cmd("tabclose")
end
target.reset()
support.configure({ output = { cmux = { enabled = false, cli = fixture_cli, dispatch_timeout_ms = 300 } } })
print("PASS target unit suite (provider routing)")

-- 13. U3 picker: multi-provider rows, sanitized titles, stable identity keys, narrow layout,
-- bound marker across same pane id on different hosts.
local rm_picker = require("s2t.output.receiver_manager")
local orig_ensure_picker = rm_picker.ensure_ready
local orig_list_picker = target.list_candidates
local had_fzf_picker = package.loaded["fzf-lua"]
support.configure({
  output = {
    cmux = { enabled = false, dispatch_timeout_ms = 300 },
    tmux = { enabled = true, local_enabled = true, hosts = { { ssh = "HostB" } }, dispatch_timeout_ms = 300 },
  },
})
rm_picker.ensure_ready = function(opts, cb)
  if type(opts) == "function" then cb = opts end
  vim.schedule(function() cb({ ok = true, verified = true }) end)
end
local picker_local = {
  source = "tmux", host_label = "本机",
  location = { type = "tmux", pane_id = "%3", tmux_session_id = "$1", window_id = "@2",
    pane_tty = "/dev/ttys003", socket = "/tmp/tmux-501/default", server_pid = 4242,
    server_start = "Mon Dec 19 10:00:00 2026" },
  pane_id = "%3", session_name = "work\r\nname", window_name = "claude\7title",
  agent = "claude", session_id = "sess-local", generation = 5, label = "bad\nlabel",
  cwd = vim.env.HOME .. "/Dev/lua/S2T.nvim",
  visible = false, attached = false, reason = "detached",
}
local picker_ssh = {
  source = "ssh", host = "HostB", host_label = "HostB",
  location = { type = "tmux", pane_id = "%3", tmux_session_id = "$1", window_id = "@2",
    pane_tty = "/dev/pts/4", socket = "/tmp/tmux-1000/default", server_pid = 5555,
    server_start = "Mon Dec 19 10:01:00 2026" },
  pane_id = "%3", session_name = "remote", window_name = "claude",
  agent = "claude", session_id = "sess-ssh", generation = 9, label = "HostB label",
  cwd = "/tmp/remote project",
  visible = true, attached = true,
}
target.list_candidates = function(opts, cb)
  vim.schedule(function()
    cb({ ok = true, candidates = { vim.deepcopy(picker_local), vim.deepcopy(picker_ssh) } })
  end)
end
local captured = nil
package.loaded["fzf-lua"] = {
  fzf_exec = function(lines, opts)
    captured = { lines = lines, opts = opts }
  end,
}
local function show_and_capture()
  captured = nil
  require("s2t.ui.fzf.targets").show()
  support.wait(function() return captured ~= nil end, 1500)
  return captured
end
local prev_columns = vim.o.columns
vim.o.columns = 140
local first = show_and_capture()
vim.o.columns = prev_columns
support.eq(#first.lines, 2, "picker lists both same-pane candidates")
local keys_seen = {}
for _, line in ipairs(first.lines) do
  local key, display = line:match("^([^\t]+)\t(.*)$")
  support.truthy(key ~= nil and display ~= nil, "picker line has stable key and display")
  keys_seen[key] = display
  support.truthy(display:find("[%c]") == nil, "picker display has no control characters")
end
support.eq(vim.tbl_count(keys_seen), 2, "same pane ids on different hosts have distinct keys")
local local_line, ssh_line = nil, nil
for _, line in ipairs(first.lines) do
  local _, display = line:match("^([^\t]+)\t(.*)$")
  if display:find("本机", 1, true) then local_line = line; end
  if display:find("HostB", 1, true) then ssh_line = line; end
end
support.truthy(local_line ~= nil and ssh_line ~= nil, "both provider rows present")
local local_display = local_line:match("\t(.*)$")
support.truthy(local_display:find("%3", 1, true) ~= nil, "local row shows short pane id")
support.truthy(local_display:find("claude", 1, true) ~= nil, "local row shows client")
support.truthy(local_display:find("work", 1, true) ~= nil, "local row sanitized title retained")
support.truthy(local_display:find("~/Dev/lua/S2T.nvim", 1, true) ~= nil, "local row shows short working directory")
local ssh_display = ssh_line:match("\t(.*)$")
support.truthy(ssh_display:find("/tmp/remote project", 1, true) ~= nil, "ssh row shows working directory")
support.truthy(local_display:find("后台", 1, true) ~= nil or local_display:find("已分离", 1, true) ~= nil
  or local_display:find("detached", 1, true) ~= nil or local_display:find("隐藏", 1, true) ~= nil,
  "background target marked")
local preview_text = first.opts.preview({ local_line })
support.truthy(preview_text:find("主机", 1, true) ~= nil, "preview shows host label")
support.truthy(preview_text:find("终端位置", 1, true) ~= nil, "preview shows terminal position")
support.truthy(preview_text:find("客户端", 1, true) ~= nil, "preview shows client")
support.truthy(preview_text:find("工作目录: " .. vim.env.HOME .. "/Dev/lua/S2T.nvim", 1, true) ~= nil,
  "preview shows full Claude working directory")
support.truthy(preview_text:find("完整 Surface UUID", 1, true) == nil,
  "tmux preview omits empty cmux surface UUID")
support.truthy(preview_text:find("完整 Workspace UUID", 1, true) == nil,
  "tmux preview omits empty cmux workspace UUID")
support.truthy(preview_text:find("nil", 1, true) == nil, "tmux preview does not print nil fields")
support.truthy(preview_text:find("tmux 会话:", 1, true) ~= nil, "tmux preview shows tmux session")
support.truthy(preview_text:find("tmux 窗口:", 1, true) ~= nil, "tmux preview shows tmux window")
support.truthy(preview_text:find("tmux 窗格: %3", 1, true) ~= nil, "tmux preview shows tmux pane")
support.truthy((preview_text:gsub("\n", "")):find("[%c]") == nil, "preview text sanitized")

-- Narrow window prioritizes host and short id.
local saved_columns = vim.o.columns
vim.o.columns = 60
local narrow = show_and_capture()
vim.o.columns = saved_columns
for _, line in ipairs(narrow.lines) do
  local display = line:match("\t(.*)$")
  support.truthy(display:find("%3", 1, true) ~= nil, "narrow row shows short id")
  support.truthy(display:find("本机", 1, true) ~= nil or display:find("HostB", 1, true) ~= nil,
    "narrow row shows host")
  support.truthy(display:find("[%c]") == nil, "narrow row sanitized")
end

-- Selecting the ssh row binds HostB even though both rows share pane %3; bound marker follows identity key.
first.opts.actions["default"]({ ssh_line })
support.wait(function() return target.get() ~= nil end, 1000)
support.eq(target.get().source, "ssh", "picker bound ssh candidate")
support.eq(target.get().host, "HostB", "picker bound correct host for duplicate pane id")
local after_bind = show_and_capture()
for _, line in ipairs(after_bind.lines) do
  local _, display = line:match("^([^\t]+)\t(.*)$")
  if display:find("HostB", 1, true) then
    support.truthy(display:find("●", 1, true) ~= nil, "bound marker on selected ssh row")
  else
    support.truthy(display:find("●", 1, true) == nil, "bound marker absent on same-pane local row")
  end
end

-- Connected tmux target in a background pane keeps its ready badge instead of
-- being reported as hidden (tmux allows background delivery).
local connected_bg = vim.deepcopy(picker_local)
connected_bg.receiver_status = "connected"
connected_bg.receiver_reason = "ok"
connected_bg.receiver_ready = true
connected_bg.receiver_status_text = "已连接"
connected_bg.delivery_status = "connected"
connected_bg.delivery_status_text = "已连接"
connected_bg.delivery_reason = "ok"
connected_bg.delivery_next_step = "可发送 Ctrl+S 填入 / Enter 提交"
connected_bg.actions = { fill = true, submit = true }
connected_bg.visible = false
connected_bg.reason = "pane_background"
target.list_candidates = function(_, cb)
  vim.schedule(function() cb({ ok = true, candidates = { connected_bg } }) end)
end
local bg_capture = show_and_capture()
local bg_display = bg_capture.lines[1]:match("\t(.*)$")
support.truthy(bg_display:find("可绑定", 1, true) ~= nil, "background connected tmux row stays bindable")
support.truthy(bg_display:find("后台", 1, true) ~= nil, "background connected tmux row marked background")
support.truthy(bg_display:find("隐藏", 1, true) == nil, "background connected tmux row not marked hidden")

rm_picker.ensure_ready = orig_ensure_picker
target.list_candidates = orig_list_picker
package.loaded["fzf-lua"] = had_fzf_picker
target.reset()
support.configure({
  output = {
    cmux = { enabled = false, dispatch_timeout_ms = 300 },
    tmux = { enabled = false, local_enabled = true, hosts = {}, dispatch_timeout_ms = 300 },
  },
})

-- Disabled-provider message explains the actual reason instead of hardcoding
-- both switches as false.
local function disabled_echoes(opts)
  support.configure({
    output = {
      cmux = { enabled = opts.cmux == true, dispatch_timeout_ms = 300 },
      tmux = {
        enabled = opts.tmux == true,
        local_enabled = opts.local_on ~= false,
        hosts = opts.hosts or {},
        dispatch_timeout_ms = 300,
      },
    },
  })
  local saved_tmux = vim.env.TMUX
  local saved_cmux_surface = vim.env.CMUX_SURFACE_ID
  vim.env.TMUX = opts.runtime == "tmux" and "/tmp/tmux-501/default,123,0" or nil
  vim.env.CMUX_SURFACE_ID = opts.runtime == "cmux" and "surface-current" or nil
  local echoed = {}
  local original_echo = vim.api.nvim_echo
  vim.api.nvim_echo = function(chunks)
    local text = ""
    for _, chunk in ipairs(chunks or {}) do text = text .. tostring(chunk[1] or "") end
    echoed[#echoed + 1] = text
  end
  local ok, err = pcall(function() require("s2t.ui.fzf.targets").show() end)
  vim.api.nvim_echo = original_echo
  vim.env.TMUX = saved_tmux
  vim.env.CMUX_SURFACE_ID = saved_cmux_surface
  if not ok then error(err) end
  return table.concat(echoed, "\n")
end

local msg_both_disabled = disabled_echoes({ cmux = false, tmux = false, runtime = "none" })
support.truthy(msg_both_disabled:find("output.cmux.enabled=false", 1, true) ~= nil,
  "both disabled message reports cmux flag")
support.truthy(msg_both_disabled:find("output.tmux.enabled=false", 1, true) ~= nil,
  "both disabled message reports tmux flag")

local msg_tmux_hides_cmux = disabled_echoes({ cmux = true, tmux = false, runtime = "tmux" })
support.truthy(msg_tmux_hides_cmux:find("tmux", 1, true) ~= nil,
  "tmux runtime message mentions tmux")
support.truthy(msg_tmux_hides_cmux:find("output.cmux.enabled=false", 1, true) == nil,
  "tmux runtime message does not falsely report cmux flag disabled")
support.truthy(msg_tmux_hides_cmux:find("output.tmux.enabled=false", 1, true) ~= nil,
  "tmux runtime message reports tmux flag disabled")

local msg_cmux_hides_tmux = disabled_echoes({ cmux = false, tmux = true, runtime = "cmux" })
support.truthy(msg_cmux_hides_tmux:find("cmux", 1, true) ~= nil,
  "cmux runtime message mentions cmux")
support.truthy(msg_cmux_hides_tmux:find("output.tmux.enabled=false", 1, true) == nil,
  "cmux runtime message does not falsely report tmux flag disabled")
support.truthy(msg_cmux_hides_tmux:find("output.cmux.enabled=false", 1, true) ~= nil,
  "cmux runtime message reports cmux flag disabled")

support.configure({
  output = {
    cmux = { enabled = false, dispatch_timeout_ms = 300 },
    tmux = { enabled = false, local_enabled = true, hosts = {}, dispatch_timeout_ms = 300 },
  },
})
print("PASS target unit suite (picker tmux rows)")

;(function()
 -- 14. ssh_tty binding validation, identity keys and snapshot authorization binding.
  support.configure({
    output = {
      cmux = { enabled = false },
      tmux = {
        enabled = true, local_enabled = false, dispatch_timeout_ms = 300,
        hosts = { { ssh = "HostB", alias = "Nuc" } },
      },
    },
  })
  target.reset()
  local tty_cand = {
    source = "ssh", host = "HostB", host_label = "Nuc", agent = "claude",
    session_id = "sess-tty-u1", generation = 7,
    location = { type = "ssh_tty", tty = "/dev/pts/2", location_id = "lid-1" },
    actions = { fill = true, submit = true },
  }
  local tty_b, tty_err = target.bind(tab1, tty_cand)
  assert(tty_b, tostring(tty_err))
  support.eq(tty_b.label, "Nuc · SSH · pts/2 · Claude · sessttyu", "unit ssh_tty label derived cleanly")
  support.eq(tty_b.pane_id, nil, "unit ssh_tty binding has no pane_id")
  support.eq(tty_b.location.location_id, "lid-1", "unit ssh_tty location_id kept")

  local no_lid = vim.tbl_deep_extend("force", {}, tty_cand, {
    location = { type = "ssh_tty", tty = "/dev/pts/2" }, location_id = nil,
  })
  no_lid.location.location_id = nil
  support.eq(target.bind(tab2, no_lid), nil, "ssh_tty missing location_id rejected")
  local tmux_lid_mismatch = vim.deepcopy(tty_cand)
  tmux_lid_mismatch.generation = nil
  support.eq(target.bind(tab2, tmux_lid_mismatch), nil, "ssh_tty missing generation rejected")
  local fake_local_tty = vim.tbl_deep_extend("force", {}, tty_cand, { source = "tmux" })
  support.eq(target.bind(tab2, fake_local_tty), nil, "ssh_tty with source=tmux rejected")
  local unknown_host_tty = vim.tbl_deep_extend("force", {}, tty_cand, { host = "UnconfiguredHost" })
  support.eq(target.bind(tab2, unknown_host_tty), nil, "ssh_tty on unconfigured SSH host rejected")
  local same_tty_diff_loc = vim.tbl_deep_extend("force", {}, tty_cand, {
    location = { type = "ssh_tty", tty = "/dev/pts/2", location_id = "lid-2" },
  })
  support.truthy(target.target_identity_key(tty_b) ~= target.target_identity_key(same_tty_diff_loc),
    "same TTY path with different location_id never collapses to one identity")
  local snap_tty = assert(target.snapshot(tab1))
  support.eq(target.is_authorized(tab1, snap_tty.auth_id, snap_tty), true, "snapshot authorizes exact target")
  local tampered_tty = vim.tbl_deep_extend("force", {}, snap_tty, { generation = 8 })
  support.eq(target.is_authorized(tab1, snap_tty.auth_id, tampered_tty), false,
    "snapshot auth rejects tampered generation")
  local tampered_loc = vim.deepcopy(snap_tty)
  tampered_loc.location.location_id = "lid-other"
  support.eq(target.is_authorized(tab1, snap_tty.auth_id, tampered_loc), false,
    "snapshot auth rejects tampered location_id")
  target.reset()
  support.configure({
    output = {
      cmux = { enabled = false, dispatch_timeout_ms = 300 },
      tmux = { enabled = false, local_enabled = true, hosts = {}, dispatch_timeout_ms = 300 },
    },
  })
  print("PASS target unit suite (ssh_tty binding)")

end)()
