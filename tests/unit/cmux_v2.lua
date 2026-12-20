local support = dofile("tests/support.lua")

local WS = "ws_11111111111111111111111111111111"
local WS_HIDDEN = "ws_22222222222222222222222222222222"
local LEGACY_WS = "a9ced0ac-f1d0-468f-b977-deb1a11f3802"
local LEGACY_WS_HIDDEN = "b7aa8a87-e3f1-4c75-b4f9-3f81334db481"

local SELF = "term_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
local CLAUDE1 = "term_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
local OTHER = "term_cccccccccccccccccccccccccccccccc"
local HIDDEN = "term_dddddddddddddddddddddddddddddddd"
local BROWSER = "browser_ffffffffffffffffffffffffffffffff"

local PANE1 = "pane_11111111111111111111111111111111"
local PANE2 = "pane_22222222222222222222222222222222"
local PANE3 = "pane_33333333333333333333333333333333"
local SCREEN1 = "screen_11111111111111111111111111111111"
local SCREEN2 = "screen_22222222222222222222222222222222"

local function snapshot()
  return {
    workspaces = {
      { id = WS, index = 1, name = "S2T.nvim", focused = true, extra = { key = LEGACY_WS } },
      { id = WS_HIDDEN, index = 2, name = "Hidden Workspace", focused = false,
        extra = { key = LEGACY_WS_HIDDEN } },
    },
    screens = {
      { id = SCREEN1, workspace_id = WS, index = 0, focused = true,
        layout = {
          active_pane_id = PANE2,
          zoomed_pane_id = nil,
          root = {
            kind = "split",
            first = { kind = "leaf", pane_id = PANE1, tab_ids = { "tab_self", "tab_browser" },
              active_tab_id = "tab_self" },
            second = { kind = "leaf", pane_id = PANE2,
              tab_ids = { "tab_claude1", "tab_unselected" }, active_tab_id = "tab_claude1" },
          },
        } },
      { id = SCREEN2, workspace_id = WS_HIDDEN, index = 0, focused = false,
        layout = {
          active_pane_id = PANE3,
          root = { kind = "leaf", pane_id = PANE3, tab_ids = { "tab_hidden" },
            active_tab_id = "tab_hidden" },
        } },
    },
    panes = {
      { id = PANE1, screen_id = SCREEN1, focused = false, zoomed = false },
      { id = PANE2, screen_id = SCREEN1, focused = false, zoomed = false },
      { id = PANE3, screen_id = SCREEN2, focused = false, zoomed = false },
    },
    tabs = {
      { id = "tab_self", index = 0, pane_id = PANE1, content_id = SELF,
        content_kind = "terminal", name = "Neovim", focused = true },
      { id = "tab_browser", index = 1, pane_id = PANE1, content_id = BROWSER,
        content_kind = "conversation", name = "Home", focused = false },
      { id = "tab_claude1", index = 0, pane_id = PANE2, content_id = CLAUDE1,
        content_kind = "terminal", name = "Claude Code", focused = true },
      { id = "tab_unselected", index = 1, pane_id = PANE2, content_id = OTHER,
        content_kind = "terminal", name = "Other tab", focused = false },
      { id = "tab_hidden", index = 0, pane_id = PANE3, content_id = HIDDEN,
        content_kind = "terminal", name = "Hidden Terminal", focused = true },
    },
    terminals = {
      { id = SELF, tab_id = "tab_self", title = "nvim title", cwd = "/tmp/s2t-v2" },
      { id = CLAUDE1, tab_id = "tab_claude1", title = "Claude Code", cwd = "/tmp/s2t-v2" },
      { id = OTHER, tab_id = "tab_unselected", title = "Other", cwd = "/tmp/s2t-v2" },
      { id = HIDDEN, tab_id = "tab_hidden", title = "Hidden", cwd = "/tmp/elsewhere" },
    },
    caller = { terminal_id = SELF, workspace = WS },
  }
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

-- 1. cmux 2.x snapshot parsing
local parsed = assert(cmux.parse_topology(snapshot()))
support.eq(#parsed.targets, 5, "snapshot surfaces parsed")
support.eq(parsed.caller_surface_id, SELF, "snapshot caller terminal id")
support.eq(parsed.caller_workspace_id, WS, "snapshot caller workspace id")
local c1 = parsed.by_surface[CLAUDE1]
support.truthy(c1 ~= nil, "claude terminal parsed")
support.eq(c1.workspace_id, WS, "snapshot workspace id")
support.eq(c1.legacy_workspace_id, LEGACY_WS, "snapshot legacy workspace key preserved")
support.eq(c1.pane_id, PANE2, "snapshot pane id")
support.eq(c1.short_id, "bbbbbbbb", "snapshot prefixed short id uses hex stem")
support.eq(c1.visible, true, "selected tab visible")
support.eq(c1.surface_title, "Claude Code", "tab name is surface title")
support.eq(parsed.by_surface[OTHER].hidden_reason, "surface_hidden", "unselected tab hidden")
support.eq(parsed.by_surface[HIDDEN].visible, false, "hidden workspace surface hidden")
support.eq(parsed.by_surface[HIDDEN].hidden_reason, "workspace_hidden", "hidden workspace reason")
support.eq(parsed.by_surface[BROWSER].surface_type, "browser", "conversation tab classified browser")
support.truthy(parsed.by_surface[OTHER] ~= nil, "unselected target retained")

local raw_candidates = cmux.list_candidates(parsed)
local raw_ids = {}
for _, c in ipairs(raw_candidates) do
  raw_ids[c.surface_id] = c
end
support.truthy(raw_ids[SELF] == nil, "self terminal excluded")
support.truthy(raw_ids[BROWSER] == nil, "browser tab excluded")
support.truthy(raw_ids[CLAUDE1] ~= nil, "other terminal kept")

-- Legacy workspace key (lowercase UUID in snapshot) matches hub session env
-- value (uppercase UUID) during receiver readiness classification.
local sessions = {
  { agent = "claude", surface_id = CLAUDE1, session_id = "sess-v2-1", status = "idle",
    name = "one", cwd = "/tmp/s2t-v2" },
  { agent = "claude", surface_id = OTHER, session_id = "sess-v2-2", status = "idle",
    name = "two", cwd = "/tmp/elsewhere" },
  { agent = "claude", surface_id = HIDDEN, session_id = "sess-v2-3", status = "idle",
    name = "hidden", cwd = "/tmp/elsewhere" },
}
local inspect = {
  status = "verified",
  sessions = {
    { agent = "claude", session_id = "sess-v2-1", surface_id = CLAUDE1,
      workspace_id = string.upper(LEGACY_WS), live = true, generation = 1,
      actions = { fill = true, submit = true } },
  },
}
local list_res = await(function(cb)
  target.list_candidates({
    parsed = parsed,
    sessions = sessions,
    receiver_inspect = inspect,
    force = true,
    current_cwd = "/tmp/s2t-v2",
  }, cb)
end)
support.eq(list_res.ok, true, "v2 list candidates ok")
local by_id = {}
for _, c in ipairs(list_res.candidates or {}) do
  by_id[c.surface_id] = c
end
support.truthy(by_id[CLAUDE1] ~= nil, "same-workspace v2 candidate kept")
support.truthy(by_id[OTHER] ~= nil, "same-workspace unselected tab candidate kept")
support.eq(by_id[HIDDEN], nil, "out-of-scope hidden workspace candidate filtered")
support.eq(by_id[CLAUDE1].receiver_status, "connected",
  "legacy workspace alias matches receiver session")
support.eq(by_id[CLAUDE1].legacy_workspace_id, LEGACY_WS, "candidate keeps legacy workspace alias")

-- 2. Fixture CLI: classic tree failure falls back to cmux 2.x snapshot/identify
-- and flash falls back to the targeted action command.
local fixture_cli = vim.fn.fnamemodify("tests/fixtures/cmux.lua", ":p")
local log_path = support.root .. "/cmux-v2-cli.log"
vim.fn.delete(log_path)
local saved_env = {
  S2T_CMUX_FIXTURE_V2 = vim.env.S2T_CMUX_FIXTURE_V2,
  S2T_CMUX_FIXTURE_LOG = vim.env.S2T_CMUX_FIXTURE_LOG,
  S2T_CMUX_FIXTURE_TOPOLOGY = vim.env.S2T_CMUX_FIXTURE_TOPOLOGY,
  S2T_CMUX_FIXTURE_IDENTIFY = vim.env.S2T_CMUX_FIXTURE_IDENTIFY,
  S2T_CMUX_FIXTURE_FLASH_FAIL = vim.env.S2T_CMUX_FIXTURE_FLASH_FAIL,
}
support.configure({ output = { cmux = { enabled = true, cli = fixture_cli, dispatch_timeout_ms = 5000 } } })
vim.env.S2T_CMUX_FIXTURE_V2 = "1"
vim.env.S2T_CMUX_FIXTURE_LOG = log_path
vim.env.S2T_CMUX_FIXTURE_TOPOLOGY = vim.json.encode(snapshot())
vim.env.S2T_CMUX_FIXTURE_IDENTIFY = vim.json.encode({
  caller = { terminal_id = SELF, workspace = WS },
})
vim.env.S2T_CMUX_FIXTURE_FLASH_FAIL = ""

local topo_res = await(function(cb)
  cmux.fetch_topology({ force = true, cli = fixture_cli, timeout_ms = 5000 }, cb)
end, 15000)
support.eq(topo_res.ok, true, "v2 fetch_topology ok")
support.eq(topo_res.parsed.caller_surface_id, SELF, "v2 fixture caller surface")
support.eq(topo_res.parsed.caller_workspace_id, WS, "v2 fixture caller workspace")
local preview_res = await(function(cb)
  target.preview(topo_res.parsed.by_surface[CLAUDE1], {
    force = true,
    cli = fixture_cli,
    flash = true,
    timeout_ms = 5000,
  }, cb)
end, 15000)
support.eq(preview_res.status, "ok", "v2 preview visible ok")
support.eq(preview_res.visible, true, "v2 preview visible")
support.eq(preview_res.flashed, true, "v2 preview flash via targeted action")

local saw_snapshot, saw_action_flash, saw_legacy_flash = false, false, false
for _, line in ipairs(vim.split(support.read_file(log_path) or "", "\n")) do
  if line ~= "" then
    local call = vim.json.decode(line)
    local args = call.args or {}
    local joined = table.concat(args, " ")
    if joined:find("session current snapshot", 1, true) then
      saw_snapshot = true
    end
    if joined:find("action run triggerFlash", 1, true) then
      saw_action_flash = true
      support.truthy(joined:find(PANE2, 1, true) ~= nil, "v2 flash targets pane id")
    end
    if args[1] == "trigger-flash" then
      saw_legacy_flash = true
    end
  end
end
support.truthy(saw_snapshot, "v2 fixture used snapshot command")
support.truthy(saw_action_flash, "v2 fixture used targeted flash action")
support.truthy(saw_legacy_flash, "v2 fixture attempted legacy flash before fallback")

for key, value in pairs(saved_env) do
  vim.env[key] = value
end
