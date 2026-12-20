local support = dofile("tests/support.lua")

-- cmux 2.x nightly contract tests.
-- The fixture snapshot deliberately carries stale `focused` flags on
-- workspaces/screens/panes (matching cmux 2.0.0-nightly where those fields
-- lag behind the actual window); `window list` is the authoritative focus
-- source and the plugin must not trust the stale snapshot flags.

local WS1 = "ws_11111111111111111111111111111111"
local WS_HIDDEN = "ws_22222222222222222222222222222222"
local WS_OTHER = "ws_33333333333333333333333333333333"
local WS_OFFSCREEN = "ws_44444444444444444444444444444444"
local LEGACY_WS = "a9ced0ac-f1d0-468f-b977-deb1a11f3802"
local LEGACY_WS_HIDDEN = "b7aa8a87-e3f1-4c75-b4f9-3f81334db481"
local LEGACY_WS_OTHER = "79edf487-727b-4a2e-a12d-cb8e8ba1ce12"
local LEGACY_WS_OFFSCREEN = "901a716c-c86d-4104-8ef1-34362a5fe082"

local SELF = "term_aaaa0001000000000000000000000001"
local CLAUDE1 = "term_bbbb0001000000000000000000000002"
local OTHER = "term_bbbb0002000000000000000000000003"
local CLAUDE2 = "term_cccc0001000000000000000000000004"
local HIDDEN = "term_dddd0001000000000000000000000005"
local INACTIVE = "term_eeee0001000000000000000000000006"
local OFFSCREEN = "term_ffff0001000000000000000000000007"
local BROWSER = "browser_ffffffffffffffffffffffffffffffff"

local PANE1 = "pane_11111111111111111111111111111111"
local PANE2 = "pane_22222222222222222222222222222222"
local PANE3 = "pane_33333333333333333333333333333333"
local PANE4 = "pane_44444444444444444444444444444444"
local PANE5 = "pane_55555555555555555555555555555555"
local PANE6 = "pane_66666666666666666666666666666666"
local PANE7 = "pane_77777777777777777777777777777777"

local SCREEN1 = "screen_11111111111111111111111111111111"
local SCREEN_HIDDEN = "screen_22222222222222222222222222222222"
local SCREEN_OTHER = "screen_33333333333333333333333333333333"
local SCREEN_OFFSCREEN = "screen_44444444444444444444444444444444"
local SCREEN1B = "screen_55555555555555555555555555555555"

local function leaf(pane_id, tab_ids, active_tab_id)
  return {
    kind = "leaf",
    pane_id = pane_id,
    tab_ids = tab_ids,
    active_tab_id = active_tab_id,
  }
end

local function screen1_layout(overrides)
  local layout = {
    active_pane_id = PANE1,
    zoomed_pane_id = nil,
    root = {
      kind = "viewport",
      columns = {
        {
          column_id = "split_dock",
          dock = { allow_tabs = true, edge = "left", mode = "docked", pinned = true },
          root = leaf(PANE1, { "tab_self", "tab_browser" }, "tab_self"),
        },
        {
          column_id = "split_main",
          root = {
            kind = "split",
            direction = "vertical",
            first = leaf(PANE2, { "tab_claude1", "tab_unselected" }, "tab_claude1"),
            second = leaf(PANE3, { "tab_claude2" }, "tab_claude2"),
          },
        },
      },
    },
  }
  if overrides then
    layout = vim.tbl_deep_extend("force", layout, overrides)
  end
  return layout
end

local function snapshot(mutator)
  local s = {
    workspaces = {
      -- Stale snapshot focus: WS_HIDDEN claims focused=true while the real
      -- key window (`window list`) is on WS1.
      { id = WS1, index = 1, name = "S2T.nvim", focused = false,
        extra = { key = LEGACY_WS } },
      { id = WS_HIDDEN, index = 2, name = "Hidden Workspace", focused = true,
        extra = { key = LEGACY_WS_HIDDEN } },
      { id = WS_OTHER, index = 3, name = "Other Window", focused = false,
        extra = { key = LEGACY_WS_OTHER } },
      { id = WS_OFFSCREEN, index = 4, name = "Offscreen Window", focused = false,
        extra = { key = LEGACY_WS_OFFSCREEN } },
    },
    screens = {
      { id = SCREEN1, workspace_id = WS1, index = 0, focused = false,
        layout = screen1_layout() },
      { id = SCREEN_HIDDEN, workspace_id = WS_HIDDEN, index = 0, focused = true,
        layout = {
          active_pane_id = PANE4,
          zoomed_pane_id = nil,
          root = leaf(PANE4, { "tab_hidden" }, "tab_hidden"),
        } },
      { id = SCREEN_OTHER, workspace_id = WS_OTHER, index = 0, focused = false,
        layout = {
          active_pane_id = PANE5,
          zoomed_pane_id = nil,
          root = leaf(PANE5, { "tab_inactive" }, "tab_inactive"),
        } },
      { id = SCREEN_OFFSCREEN, workspace_id = WS_OFFSCREEN, index = 0, focused = false,
        layout = {
          active_pane_id = PANE6,
          zoomed_pane_id = nil,
          root = leaf(PANE6, { "tab_offscreen" }, "tab_offscreen"),
        } },
    },
    panes = {
      { id = PANE1, screen_id = SCREEN1, focused = false, zoomed = false },
      { id = PANE2, screen_id = SCREEN1, focused = false, zoomed = false },
      { id = PANE3, screen_id = SCREEN1, focused = false, zoomed = false },
      { id = PANE4, screen_id = SCREEN_HIDDEN, focused = true, zoomed = false },
      { id = PANE5, screen_id = SCREEN_OTHER, focused = false, zoomed = false },
      { id = PANE6, screen_id = SCREEN_OFFSCREEN, focused = false, zoomed = false },
    },
    tabs = {
      { id = "tab_self", index = 0, pane_id = PANE1, content_id = SELF,
        content_kind = "terminal", name = "Neovim", focused = true },
      { id = "tab_browser", index = 1, pane_id = PANE1, content_id = BROWSER,
        content_kind = "conversation", name = "Home", focused = false },
      { id = "tab_claude1", index = 0, pane_id = PANE2, content_id = CLAUDE1,
        content_kind = "terminal", name = "Claude Code", focused = true },
      { id = "tab_unselected", index = 1, pane_id = PANE2, content_id = OTHER,
        content_kind = "terminal", name = nil, focused = false },
      { id = "tab_claude2", index = 0, pane_id = PANE3, content_id = CLAUDE2,
        content_kind = "terminal", name = "OMP", focused = true },
      { id = "tab_hidden", index = 0, pane_id = PANE4, content_id = HIDDEN,
        content_kind = "terminal", name = "Hidden Terminal", focused = true },
      { id = "tab_inactive", index = 0, pane_id = PANE5, content_id = INACTIVE,
        content_kind = "terminal", name = "Other Window Terminal", focused = true },
      { id = "tab_offscreen", index = 0, pane_id = PANE6, content_id = OFFSCREEN,
        content_kind = "terminal", name = "Offscreen Terminal", focused = true },
    },
    terminals = {
      { id = SELF, tab_id = "tab_self", title = "nvim title", cwd = "/tmp/s2t-v2" },
      { id = CLAUDE1, tab_id = "tab_claude1", title = "Claude Code", cwd = "/tmp/s2t-v2" },
      { id = OTHER, tab_id = "tab_unselected", title = "Other terminal title", cwd = "/tmp/elsewhere" },
      { id = CLAUDE2, tab_id = "tab_claude2", title = "OMP", cwd = "/tmp/s2t-v2" },
      { id = HIDDEN, tab_id = "tab_hidden", title = "Hidden", cwd = "/tmp/elsewhere" },
      { id = INACTIVE, tab_id = "tab_inactive", title = "Inactive", cwd = "/tmp/elsewhere" },
      { id = OFFSCREEN, tab_id = "tab_offscreen", title = "Offscreen", cwd = "/tmp/elsewhere" },
    },
  }
  if mutator then
    mutator(s)
  end
  return s
end

local function identify(mutator)
  local id = {
    version = "2.0.0-nightly.5063012277301",
    caller = {
      terminal_id = SELF,
      pane = PANE1,
      screen = SCREEN1,
      tab = "tab_self",
      workspace = WS1,
      is_caller = true,
    },
  }
  if mutator then
    mutator(id)
  end
  return id
end

local function window_list(mutator)
  local wins = {
    { id = "win_1", key = "key-1", key_window = true, visible = true,
      workspace = WS1, focused_pane = PANE1, workspaces = { WS1, WS_HIDDEN } },
    { id = "win_2", key = "key-2", key_window = false, visible = true,
      workspace = WS_OTHER, focused_pane = PANE5, workspaces = { WS_OTHER } },
    { id = "win_3", key = "key-3", key_window = false, visible = false,
      workspace = WS_OFFSCREEN, focused_pane = PANE6, workspaces = { WS_OFFSCREEN } },
  }
  if mutator then
    mutator(wins)
  end
  return wins
end

local function workspace_list(mutator)
  local list = {
    { id = WS1, name = "S2T.nvim", focused = true, index = 1 },
    { id = WS_HIDDEN, name = "Hidden Workspace", focused = false, index = 2 },
    { id = WS_OTHER, name = "Other Window", focused = false, index = 3 },
    { id = WS_OFFSCREEN, name = "Offscreen Window", focused = false, index = 4 },
  }
  if mutator then
    mutator(list)
  end
  return list
end

support.configure({ output = { cmux = { enabled = false } } })
local cmux = require("s2t.output.cmux")
local target = require("s2t.core.target")
target.reset()

local function await(call, timeout)
  local done, result = false, nil
  call(function(res)
    result = res
    done = true
  end)
  support.wait(function() return done end, timeout or 5000)
  return result
end

local function parse(overrides)
  overrides = overrides or {}
  local snap = overrides.snapshot or snapshot()
  local opts = {
    identify = overrides.identify or identify(),
    windows = overrides.windows or window_list(),
    workspaces = overrides.workspaces,
  }
  local parsed, err = cmux.parse_topology(snap, opts)
  return assert(parsed, err), err
end

-- 1. Full 2.x snapshot parsing + authoritative window-list visibility.
do
  local parsed = parse()
  support.eq(#parsed.targets, 8, "all snapshot surfaces parsed")
  support.eq(parsed.caller_surface_id, SELF, "identify terminal id becomes caller surface")
  support.eq(parsed.caller_workspace_id, WS1, "identify workspace becomes caller workspace")
  support.eq(parsed.focus.source, "window_list", "focus sourced from window list")
  support.eq(parsed.focus.workspace_id, WS1, "key window workspace is focus workspace")
  support.eq(parsed.focus.screen_id, SCREEN1, "focused pane maps to focused screen")
  support.eq(parsed.focus.pane_id, PANE1, "key window focused pane preserved")
  support.eq(parsed.focus.key_window.id, "win_1", "key window selected")

  local c1 = parsed.by_surface[CLAUDE1]
  support.truthy(c1 ~= nil, "claude terminal parsed")
  support.eq(c1.workspace_id, WS1, "workspace id")
  support.eq(c1.legacy_workspace_id, LEGACY_WS, "workspace extra.key preserved as legacy alias")
  support.eq(c1.pane_id, PANE2, "pane id preserved")
  support.eq(c1.window_id, "win_1", "owning window recorded")
  support.eq(c1.short_id, "bbbb0001", "prefixed short id uses hex stem")
  support.eq(c1.surface_title, "Claude Code", "tab name is surface title")
  support.eq(c1.cwd, "/tmp/s2t-v2", "terminal cwd carried on entry")
  support.eq(c1.visible, true, "active tab in key-window workspace visible despite stale snapshot focused=false")
  support.eq(parsed.by_surface[OTHER].surface_title, "Other terminal title",
    "empty tab name falls back to terminal title")
  support.eq(parsed.by_surface[OTHER].visible, false, "unselected tab hidden")
  support.eq(parsed.by_surface[OTHER].hidden_reason, "surface_hidden",
    "unselected tab reason")
  support.eq(parsed.by_surface[CLAUDE2].visible, true, "second pane in focused screen visible")
  support.eq(parsed.by_surface[HIDDEN].visible, false,
    "non-selected workspace hidden even though stale snapshot says focused=true")
  support.eq(parsed.by_surface[HIDDEN].hidden_reason, "workspace_hidden",
    "non-selected workspace reason")
  support.eq(parsed.by_surface[INACTIVE].hidden_reason, "window_inactive",
    "visible non-key window marked inactive")
  support.eq(parsed.by_surface[OFFSCREEN].hidden_reason, "window_hidden",
    "invisible window marked hidden")
  support.eq(parsed.by_surface[BROWSER].surface_type, "browser",
    "conversation tab classified browser")
  support.eq(parsed.by_surface[SELF].visible, true, "self surface parsed and visible")

  -- Viewport/columns/dock nested layout preserves visual pane order.
  local order = {}
  for _, entry in ipairs(parsed.targets) do
    order[#order + 1] = entry.surface_id
  end
  support.eq(order, {
    SELF, BROWSER, CLAUDE1, OTHER, CLAUDE2, HIDDEN, INACTIVE, OFFSCREEN,
  }, "viewport/columns/split layout order preserved")

  -- JSON string and wrapper inputs parse identically.
  local from_json = assert(cmux.parse_topology(vim.json.encode({
    snapshot = snapshot(),
    identify = identify(),
    windows = window_list(),
  })))
  support.eq(#from_json.targets, 8, "wrapper JSON string accepted")
  support.eq(from_json.by_surface[CLAUDE1].visible, true, "wrapper JSON visibility")
  local from_snapshot_json = assert(cmux.parse_topology(vim.json.encode(snapshot()), {
    identify = identify(),
    windows = window_list(),
  }))
  support.eq(from_snapshot_json.by_surface[CLAUDE1].visible, true,
    "snapshot JSON string with option evidence accepted")

  -- Self/browser filtering for selectable candidates.
  local raw = cmux.list_candidates(parsed)
  local seen = {}
  for _, c in ipairs(raw) do
    seen[c.surface_id] = c
  end
  support.eq(#raw, 6, "self and browser excluded from candidates")
  support.truthy(seen[CLAUDE1] ~= nil, "claude candidate kept")
  support.truthy(seen[OTHER] ~= nil, "unselected-tab candidate kept for explicit selection")
  support.eq(seen[CLAUDE1].available, true, "visible terminal candidate available")
  support.eq(seen[CLAUDE2].available, true, "visible second pane candidate available")
  support.eq(seen[HIDDEN].available, false, "hidden workspace candidate not available")
end

-- 2. Window-list focus beats the nightly stale snapshot flags in both directions.
do
  -- Inverse: snapshot claims WS1 focused, but window list is on WS_HIDDEN.
  local snap = snapshot(function(s)
    s.workspaces[1].focused = true
    s.workspaces[2].focused = false
    s.screens[1].focused = true
    s.screens[2].focused = false
  end)
  local wins = window_list(function(w)
    w[1].workspace = WS_HIDDEN
    w[1].focused_pane = PANE4
    w[1].workspaces = { WS1, WS_HIDDEN }
  end)
  local parsed = parse({ snapshot = snap, windows = wins })
  support.eq(parsed.focus.workspace_id, WS_HIDDEN, "window list focus workspace")
  support.eq(parsed.focus.screen_id, SCREEN_HIDDEN, "focus screen derived from focused pane")
  support.eq(parsed.by_surface[CLAUDE1].hidden_reason, "workspace_hidden",
    "snapshot focused=true ignored when window list selects another workspace")
  support.eq(parsed.by_surface[HIDDEN].visible, true,
    "window-list selected workspace visible even if snapshot focused=false")

  -- Window workspace may be a legacy UUID alias (resolved via extra.key).
  local alias_wins = window_list(function(w)
    w[1].workspace = string.upper(LEGACY_WS)
  end)
  local alias_parsed = parse({ windows = alias_wins })
  support.eq(alias_parsed.focus.workspace_id, WS1, "legacy workspace alias in window list resolved")

  -- Multiple panes in the focused workspace stay visible; focused pane is not the only time.
  local other_focus = window_list(function(w)
    w[1].focused_pane = PANE2
  end)
  local other_parsed = parse({ windows = other_focus })
  support.eq(other_parsed.by_surface[CLAUDE1].visible, true, "focused pane target visible")
  support.eq(other_parsed.by_surface[CLAUDE2].visible, true, "sibling pane target remains visible")

  -- If no key+visible window exists, a visible window becomes the fallback key window.
  local hidden_key = window_list(function(w)
    w[1].visible = false
    w[1].key_window = true
    w[2].key_window = false
    w[2].visible = true
  end)
  local hidden_key_parsed = parse({ windows = hidden_key })
  support.eq(hidden_key_parsed.focus.key_window.id, "win_2",
    "fallback to first visible window when none is key+visible")
  support.eq(hidden_key_parsed.by_surface[CLAUDE1].hidden_reason, "window_hidden",
    "window of key window is invisible and marked window_hidden")
  support.eq(hidden_key_parsed.by_surface[INACTIVE].visible, true,
    "fallback visible window workspace visible")

  -- Single window with visible=false hides its focused workspace.
  local invisible_all = window_list(function(w)
    for _, item in ipairs(w) do
      item.visible = false
      item.key_window = false
    end
    w[1].key_window = true
  end)
  local invisible_parsed = parse({ windows = invisible_all })
  support.eq(invisible_parsed.by_surface[CLAUDE1].hidden_reason, "window_hidden",
    "invisible key window hides its workspace")
end

-- 3. Screens, multiple screens per workspace, zoomed panes and active tabs.
do
  -- Two screens in WS1: focused_pane is on SCREEN1, so SCREEN1B targets are screen_hidden.
  local snap = snapshot(function(s)
    table.insert(s.workspaces, { id = "ws_55555555555555555555555555555555", index = 5,
      name = "Same Workspace Extra Screen", focused = false, extra = { key = "55555555-5555-4555-8555-555555555555" } })
    local extra_tab = "term_99990001000000000000000000000001"
    s.screens[1].workspace_id = "ws_55555555555555555555555555555555"
    table.insert(s.screens, {
      id = SCREEN1B,
      workspace_id = "ws_55555555555555555555555555555555",
      index = 1,
      focused = false,
      layout = { active_pane_id = PANE7, zoomed_pane_id = nil,
        root = leaf(PANE7, { "tab_other_screen" }, "tab_other_screen") },
    })
    table.insert(s.panes, { id = PANE7, screen_id = SCREEN1B, focused = false, zoomed = false })
    table.insert(s.tabs, { id = "tab_other_screen", index = 0, pane_id = PANE7,
      content_id = extra_tab, content_kind = "terminal", name = "Extra Screen", focused = true })
    table.insert(s.terminals, { id = extra_tab, tab_id = "tab_other_screen", title = "Extra Screen" })
  end)
  local wins = window_list(function(w)
    w[1].workspace = "ws_55555555555555555555555555555555"
    w[1].focused_pane = PANE1
    w[1].workspaces = { "ws_55555555555555555555555555555555", WS_HIDDEN }
  end)
  local parsed = parse({ snapshot = snap, windows = wins })
  support.eq(parsed.focus.screen_id, SCREEN1, "focused pane selects visible screen")
  local extra_target = parsed.by_surface["term_99990001000000000000000000000001"]
  support.truthy(extra_target ~= nil, "extra screen target parsed")
  support.eq(extra_target.hidden_reason, "screen_hidden", "other screen in focused workspace hidden")
  support.eq(parsed.by_surface[CLAUDE1].visible, true, "focused screen target visible")

  -- Zoomed pane: only the zoomed pane is visible, its siblings are pane_hidden.
  local zoomed_snap = snapshot(function(s)
    s.screens[1].layout.zoomed_pane_id = PANE3
  end)
  local zoomed = parse({ snapshot = zoomed_snap })
  support.eq(zoomed.by_surface[CLAUDE2].visible, true, "zoomed pane target visible")
  support.eq(zoomed.by_surface[CLAUDE1].hidden_reason, "pane_hidden",
    "sibling pane hidden while another pane is zoomed")
  support.eq(zoomed.by_surface[SELF].hidden_reason, "pane_hidden",
    "other column pane hidden while zoomed")
  support.eq(zoomed.by_surface[OTHER].hidden_reason, "pane_hidden",
    "unselected tab in hidden pane reports pane_hidden first")

  -- Layout active_tab_id beats stale tab.focused values.
  local stale_tab_snap = snapshot(function(s)
    local layout = s.screens[1].layout
    layout.root.columns[2].root.first.active_tab_id = "tab_unselected"
    for _, tab in ipairs(s.tabs) do
      if tab.id == "tab_claude1" then tab.focused = true end
      if tab.id == "tab_unselected" then tab.focused = false end
    end
  end)
  local stale_tab = parse({ snapshot = stale_tab_snap })
  support.eq(stale_tab.by_surface[OTHER].visible, true,
    "layout active_tab_id selects tab even when tab.focused disagrees")
  support.eq(stale_tab.by_surface[CLAUDE1].visible, false,
    "previously active tab hidden when active_tab_id moves")
end

-- 4. Caller identity resolution (identify + legacy aliases + surface fallback).
do
  local legacy_caller = identify(function(id)
    id.caller.workspace = string.upper(LEGACY_WS)
  end)
  local parsed = parse({ identify = legacy_caller })
  support.eq(parsed.caller_workspace_id, WS1, "legacy UUID caller workspace resolves via extra.key")

  local surface_only = identify(function(id)
    id.caller.workspace = nil
  end)
  local surface_parsed = parse({ identify = surface_only })
  support.eq(surface_parsed.caller_workspace_id, WS1,
    "caller workspace derived from caller terminal surface")

  local no_caller = identify(function(id)
    id.caller = {}
  end)
  local none_parsed = parse({ identify = no_caller })
  support.eq(none_parsed.caller_surface_id, nil, "missing identify caller stays nil")
  support.eq(none_parsed.caller_workspace_id, nil, "missing caller workspace stays nil")
end

-- 5. Fallbacks when window list is unavailable, empty, or the app has no window.
do
  local ws_fallback = assert(cmux.parse_topology(snapshot(), {
    identify = identify(),
    workspaces = workspace_list(),
  }))
  support.eq(ws_fallback.focus.source, "workspace_list", "workspace list fallback source")
  support.eq(ws_fallback.focus.workspace_id, WS1, "workspace list focused workspace")
  support.eq(ws_fallback.by_surface[CLAUDE1].visible, true, "workspace fallback marks current workspace visible")
  support.eq(ws_fallback.by_surface[HIDDEN].hidden_reason, "workspace_hidden",
    "workspace fallback hides other workspaces")

  local no_evidence = assert(cmux.parse_topology(snapshot(), { identify = identify() }))
  support.eq(no_evidence.focus.source, "snapshot", "snapshot focused fallback source")
  support.eq(no_evidence.by_surface[HIDDEN].visible, true,
    "snapshot fallback uses snapshot focused flags when no window/workspace list exists")
  support.eq(no_evidence.by_surface[CLAUDE1].hidden_reason, "workspace_hidden",
    "snapshot fallback hides workspace flagged unfocused")
end

-- 6. Parsing errors and duplicate detection.
do
  local bad_json, bad_err = cmux.parse_topology("{not json")
  support.eq(bad_json, nil, "invalid json rejected")
  support.eq(bad_err, "invalid_json", "invalid json error")

  local legacy = { windows = {}, caller = {}, active = {} }
  local legacy_parsed, legacy_err = cmux.parse_topology(legacy)
  support.eq(legacy_parsed, nil, "legacy tree topology rejected")
  support.eq(legacy_err, "invalid_topology", "legacy topology error")

  local empty, empty_err = cmux.parse_topology({})
  support.eq(empty, nil, "missing snapshot fields rejected")
  support.eq(empty_err, "invalid_topology", "missing snapshot fields error")

  local dup_short = snapshot(function(s)
    for _, tab in ipairs(s.tabs) do
      if tab.id == "tab_claude2" then tab.content_id = "term_bbbb0001ffffffffffffffffffffffff" end
    end
  end)
  local dup_parsed, dup_err = cmux.parse_topology(dup_short, {
    identify = identify(), windows = window_list(),
  })
  support.eq(dup_parsed, nil, "duplicate short id rejected")
  support.eq(dup_err, "duplicate_short_id", "duplicate short id error")

  local dup_surface = snapshot(function(s)
    for _, tab in ipairs(s.tabs) do
      if tab.id == "tab_claude2" then tab.content_id = CLAUDE1 end
    end
  end)
  local ds_parsed, ds_err = cmux.parse_topology(dup_surface, {
    identify = identify(), windows = window_list(),
  })
  support.eq(ds_parsed, nil, "duplicate surface id rejected")
  support.eq(ds_err, "duplicate_target", "duplicate surface id error")
end

-- 7. resolve_binding identity + visibility semantics.
do
  local parsed = parse()
  local ok_binding = cmux.resolve_binding(parsed, { surface_id = CLAUDE1, workspace_id = WS1 })
  support.eq(ok_binding.status, "ok", "visible binding resolves ok")
  support.eq(ok_binding.visible, true, "visible binding visible")

  local hidden_binding = cmux.resolve_binding(parsed, { surface_id = HIDDEN, workspace_id = WS_HIDDEN })
  support.eq(hidden_binding.status, "hidden", "hidden workspace binding status")
  support.eq(hidden_binding.reason, "workspace_hidden", "hidden workspace binding reason")

  local moved = cmux.resolve_binding(parsed, { surface_id = CLAUDE1, workspace_id = WS_HIDDEN })
  support.eq(moved.status, "identity_changed", "workspace change detected")
  support.eq(moved.reason, "workspace_changed", "workspace change reason")

  local missing = cmux.resolve_binding(parsed, { surface_id = "term_00000000000000000000000000000000" })
  support.eq(missing.status, "missing", "missing binding status")
  support.eq(missing.reason, "target_missing", "missing binding reason")

  local browser_binding = cmux.resolve_binding(parsed, { surface_id = BROWSER })
  support.eq(browser_binding.status, "identity_changed", "non-terminal binding rejected")
  support.eq(browser_binding.reason, "identity_changed", "non-terminal binding reason")
end

-- 8. Fixture CLI end-to-end: snapshot + identify + window list + targeted flash.
local fixture_cli = vim.fn.fnamemodify("tests/fixtures/cmux.lua", ":p")
local env_keys = {
  "S2T_CMUX_FIXTURE_LOG",
  "S2T_CMUX_FIXTURE_TOPOLOGY",
  "S2T_CMUX_FIXTURE_IDENTIFY",
  "S2T_CMUX_FIXTURE_IDENTIFY_EXIT",
  "S2T_CMUX_FIXTURE_WINDOW_LIST",
  "S2T_CMUX_FIXTURE_WINDOW_LIST_EXIT",
  "S2T_CMUX_FIXTURE_WORKSPACE_LIST",
  "S2T_CMUX_FIXTURE_WORKSPACE_LIST_EXIT",
  "S2T_CMUX_FIXTURE_SNAPSHOT_EXIT",
  "S2T_CMUX_FIXTURE_FLASH_FAIL",
  "S2T_CMUX_FIXTURE_FLASH_RAN_FALSE",
  "CMUX_TUI_TERMINAL_ID",
  "CMUX_SURFACE_ID",
  "CMUX_WORKSPACE_ID",
}
local saved_env = {}
for _, key in ipairs(env_keys) do
  saved_env[key] = vim.env[key]
end

local function restore_env()
  for _, key in ipairs(env_keys) do
    vim.env[key] = saved_env[key]
  end
end

local function clear_fixture_env()
  for _, key in ipairs(env_keys) do
    if key ~= "S2T_CMUX_FIXTURE_LOG" then
      vim.env[key] = nil
    end
  end
end

support.configure({
  output = { cmux = { enabled = true, cli = fixture_cli, dispatch_timeout_ms = 3000 } },
})
local log_path = support.root .. "/cmux-v2-cli.log"

local function set_fixture(overrides)
  clear_fixture_env()
  vim.env.S2T_CMUX_FIXTURE_LOG = log_path
  vim.env.S2T_CMUX_FIXTURE_TOPOLOGY = vim.json.encode(overrides.snapshot or snapshot())
  vim.env.S2T_CMUX_FIXTURE_IDENTIFY = vim.json.encode(overrides.identify or identify())
  vim.env.S2T_CMUX_FIXTURE_WINDOW_LIST = vim.json.encode(overrides.windows or window_list())
  vim.env.S2T_CMUX_FIXTURE_WORKSPACE_LIST = vim.json.encode(overrides.workspaces or workspace_list())
  for key, value in pairs(overrides.env or {}) do
    vim.env[key] = value
  end
end

local function read_calls()
  local calls = {}
  for line in (support.read_file(log_path) or ""):gmatch("[^\n]+") do
    calls[#calls + 1] = vim.json.decode(line)
  end
  return calls
end

local function joined_calls(calls)
  local out = {}
  for _, call in ipairs(calls) do
    out[#out + 1] = table.concat(call.args or {}, " ")
  end
  return out
end

local function fetch(extra)
  local opts = { force = true, cli = fixture_cli, timeout_ms = 3000 }
  for k, v in pairs(extra or {}) do
    opts[k] = v
  end
  return await(function(cb)
    cmux.fetch_topology(opts, cb)
  end, 15000)
end

-- 8a. Normal fixture flow: snapshot + identify + window list, targeted flash.
do
  set_fixture({})
  vim.fn.delete(log_path)
  local res = fetch()
  support.eq(res.ok, true, "fixture fetch_topology ok")
  support.eq(res.parsed.focus.source, "window_list", "fixture focus source window list")
  support.eq(res.parsed.caller_surface_id, SELF, "fixture caller surface from identify")
  support.eq(res.parsed.caller_workspace_id, WS1, "fixture caller workspace from identify")
  support.eq(res.parsed.by_surface[CLAUDE1].visible, true, "fixture stale-focus target visible")

  local calls = read_calls()
  local joined = joined_calls(calls)
  local saw_snapshot, saw_identify, saw_windows, saw_legacy = false, false, false, false
  for _, cmd in ipairs(joined) do
    if cmd:find("session current snapshot", 1, true) then saw_snapshot = true end
    if cmd:find("identify", 1, true) then saw_identify = true end
    if cmd:find("window list", 1, true) then saw_windows = true end
    if cmd:find("tree", 1, true) or cmd:find("trigger-flash", 1, true)
      or cmd:find("id-format", 1, true) then
      saw_legacy = true
    end
  end
  support.truthy(saw_snapshot, "fixture used session current snapshot")
  support.truthy(saw_identify, "fixture used identify")
  support.truthy(saw_windows, "fixture used window list")
  support.truthy(not saw_legacy, "no legacy cmux commands issued")

  vim.fn.delete(log_path)
  local preview_res = await(function(cb)
    target.preview(res.parsed.by_surface[CLAUDE1], {
      force = true,
      cli = fixture_cli,
      flash = true,
      timeout_ms = 3000,
    }, cb)
  end, 15000)
  support.eq(preview_res.status, "ok", "preview visible ok")
  support.eq(preview_res.visible, true, "preview visible")
  support.eq(preview_res.flashed, true, "preview flashed via targeted action")

  local flash_calls = read_calls()
  local saw_action_flash, saw_legacy_flash = false, false
  for _, cmd in ipairs(joined_calls(flash_calls)) do
    support.truthy(not cmd:find("focus-window", 1, true)
      and not cmd:find("select-workspace", 1, true)
      and not cmd:find("focus-pane", 1, true)
      and not cmd:find("focus-surface", 1, true),
      "no focus-changing cmux command")
    if cmd:find("action run triggerFlash", 1, true) then
      saw_action_flash = true
      support.truthy(cmd:find(PANE2, 1, true) ~= nil, "flash targets pane id")
    end
    if cmd:find("trigger-flash", 1, true) then
      saw_legacy_flash = true
    end
  end
  support.truthy(saw_action_flash, "targeted triggerFlash action invoked")
  support.truthy(not saw_legacy_flash, "legacy trigger-flash never invoked")
end

-- 8b. Flash failures: non-zero exit and ran=false; hidden target never flashes.
do
  set_fixture({})
  local res = fetch()
  vim.fn.delete(log_path)
  vim.env.S2T_CMUX_FIXTURE_FLASH_FAIL = "1"
  local failed = await(function(cb)
    target.preview(res.parsed.by_surface[CLAUDE1], {
      force = true, cli = fixture_cli, flash = true, timeout_ms = 3000,
    }, cb)
  end, 15000)
  support.eq(failed.status, "ok", "flash failure keeps visible status")
  support.eq(failed.flashed, false, "flash failure not flashed")
  support.eq(failed.flash_failed, true, "flash_failed flag set")
  support.eq(failed.flash_error, "flash_failed", "flash error name")

  vim.env.S2T_CMUX_FIXTURE_FLASH_FAIL = nil
  vim.env.S2T_CMUX_FIXTURE_FLASH_RAN_FALSE = "1"
  local not_ran = await(function(cb)
    target.preview(res.parsed.by_surface[CLAUDE1], {
      force = true, cli = fixture_cli, flash = true, timeout_ms = 3000,
    }, cb)
  end, 15000)
  support.eq(not_ran.flash_failed, true, "ran=false reported as flash failure")
  support.eq(not_ran.flash_error, "flash_failed", "ran=false error name")
  vim.env.S2T_CMUX_FIXTURE_FLASH_RAN_FALSE = nil

  vim.fn.delete(log_path)
  local hidden = await(function(cb)
    target.preview(res.parsed.by_surface[HIDDEN], {
      force = true, cli = fixture_cli, flash = true, timeout_ms = 3000,
    }, cb)
  end, 15000)
  support.eq(hidden.status, "hidden", "hidden preview status")
  support.eq(hidden.reason, "workspace_hidden", "hidden preview reason")
  support.eq(hidden.flashed, false, "hidden target not flashed")
  for _, cmd in ipairs(joined_calls(read_calls())) do
    support.truthy(not cmd:find("triggerFlash", 1, true),
      "hidden target produced no flash action command")
  end

  local direct_invalid = await(function(cb)
    cmux.flash(WS1, CLAUDE1, { force = true, cli = fixture_cli }, cb)
  end)
  support.eq(direct_invalid.ok, false, "flash without pane id rejected")
  support.eq(direct_invalid.error, "invalid_target", "flash missing pane error")
end

-- 8c. Fetch error propagation and focus fallbacks.
do
  -- Snapshot failure surfaces the CLI error reason.
  set_fixture({ env = { S2T_CMUX_FIXTURE_SNAPSHOT_EXIT = "7" } })
  local refused = fetch()
  support.eq(refused.ok, false, "snapshot failure reports error")
  support.eq(refused.error, "socket_refused", "snapshot failure reason")

  -- Identify failure falls back to cmux environment identity.
  set_fixture({ identify = {}, env = {
    S2T_CMUX_FIXTURE_IDENTIFY_EXIT = "1",
    CMUX_TUI_TERMINAL_ID = SELF,
    CMUX_WORKSPACE_ID = string.upper(LEGACY_WS),
  } })
  local env_id = fetch()
  support.eq(env_id.ok, true, "identify failure still returns topology")
  support.eq(env_id.parsed.caller_surface_id, SELF, "env terminal id used when identify fails")
  support.eq(env_id.parsed.caller_workspace_id, WS1, "env workspace alias resolved when identify fails")

  -- Window list failure falls back to workspace list focused.
  set_fixture({ env = { S2T_CMUX_FIXTURE_WINDOW_LIST_EXIT = "1" } })
  local ws_fallback = fetch()
  support.eq(ws_fallback.ok, true, "window list failure falls back to workspace list")
  support.eq(ws_fallback.parsed.focus.source, "workspace_list", "workspace list fallback focus source")
  support.eq(ws_fallback.parsed.by_surface[CLAUDE1].visible, true, "workspace list fallback visibility")

  -- Empty window list also falls back to workspace list.
  set_fixture({ env = { S2T_CMUX_FIXTURE_WINDOW_LIST = "[]" } })
  local empty_windows = fetch()
  support.eq(empty_windows.ok, true, "empty window list falls back")
  support.eq(empty_windows.parsed.focus.source, "workspace_list", "empty window list fallback source")

  -- Both window and workspace lists fail: propagate window list failure.
  set_fixture({
    env = {
      S2T_CMUX_FIXTURE_WINDOW_LIST_EXIT = "9",
      S2T_CMUX_FIXTURE_WORKSPACE_LIST_EXIT = "8",
    },
  })
  local both_fail = fetch()
  support.eq(both_fail.ok, false, "window and workspace list both failing reports error")
  support.eq(both_fail.error, "socket_refused", "both failing propagates window list reason")

  -- Window list empty and workspace list failing degrades to snapshot focused flags.
  set_fixture({
    env = {
      S2T_CMUX_FIXTURE_WINDOW_LIST = "[]",
      S2T_CMUX_FIXTURE_WORKSPACE_LIST_EXIT = "8",
    },
  })
  local degraded = fetch()
  support.eq(degraded.ok, true, "empty window list with failing workspace list degrades")
  support.eq(degraded.parsed.focus.source, "snapshot", "degraded focus source snapshot")
end

restore_env()
target.reset()

print("PASS cmux 2.x contract suite")
