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

local function topology(opts)
  opts = opts or {}
  local function surf(id, title, selected_in_pane)
    return {
      id = id,
      type = "terminal",
      title = title,
      selected_in_pane = selected_in_pane ~= false,
      selected = selected_in_pane ~= false,
      focused = false,
      active = false,
      here = false,
      url = vim.NIL,
    }
  end
  return {
    caller = { surface_id = ids.self, workspace_id = "11111111-aaaa-4aaa-8aaa-000000000001" },
    active = { surface_id = ids.self, workspace_id = "11111111-aaaa-4aaa-8aaa-000000000001" },
    windows = {
      {
        id = "10000000-0000-4000-8000-000000000001",
        index = 0,
        visible = true,
        active = true,
        selected_workspace_id = "11111111-aaaa-4aaa-8aaa-000000000001",
        workspaces = {
          {
            id = "11111111-aaaa-4aaa-8aaa-000000000001",
            title = opts.workspace_title or "S2T.nvim",
            index = 0,
            selected = true,
            active = true,
            panes = {
              {
                id = "20000000-0000-4000-8000-000000000001",
                index = 0,
                focused = true,
                surfaces = {
                  surf(ids.self, "Neovim", true),
                  { id = ids.browser, type = "browser", title = "Docs", selected_in_pane = true,
                    selected = true, focused = false, active = false, here = false,
                    index = 1, url = "https://example.test" },
                },
              },
              {
                id = "20000000-0000-4000-8000-000000000002",
                index = 1,
                focused = false,
                surfaces = {
                  surf(ids.claude1, "Claude Code", true),
                  surf(ids.unselected, "Other tab", false),
                },
              },
              {
                id = "20000000-0000-4000-8000-000000000003",
                index = 2,
                focused = false,
                surfaces = {
                  surf(ids.claude2, "Claude Code", true),
                },
              },
            },
          },
          {
            id = "33333333-bbbb-4bbb-8bbb-000000000002",
            title = "Hidden Workspace",
            index = 1,
            selected = false,
            active = false,
            panes = {
              {
                id = "20000000-0000-4000-8000-000000000004",
                index = 0,
                focused = false,
                surfaces = {
                  surf(ids.hidden, "Codex", true),
                },
              },
            },
          },
        },
      },
      {
        id = "10000000-0000-4000-8000-000000000002",
        index = 1,
        visible = true,
        active = false,
        selected_workspace_id = "44444444-cccc-4ccc-8ccc-000000000003",
        workspaces = {
          {
            id = "44444444-cccc-4ccc-8ccc-000000000003",
            title = "Other Window",
            index = 0,
            selected = true,
            active = false,
            panes = {
              {
                id = "20000000-0000-4000-8000-000000000005",
                index = 0,
                surfaces = {
                  surf(ids.inactive, "Codex", true),
                },
              },
            },
          },
        },
      },
    },
  }
end

local sessions = {
  { agent = "claude", surface_id = ids.claude1, session_id = "sess-c1", status = "idle", name = "one" },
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
dup.windows[1].workspaces[1].panes[3].surfaces[1].id = "cccc0001-ffff-4fff-8fff-000000000099"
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
support.truthy(found_hidden, "hidden target present for explicit selection")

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
moved.windows[1].workspaces[2].panes[1].surfaces[1].id = "dddd0009-0000-4000-8000-000000000009"
moved.windows[1].workspaces[1].panes[3].surfaces[1].id = c3.surface_id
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
table.remove(missing_topology.windows[1].workspaces[2].panes[1].surfaces, 1)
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
vim.env.S2T_CMUX_FIXTURE_LOG = log_path
vim.env.S2T_CMUX_FIXTURE_TOPOLOGY = vim.json.encode(topology())
vim.env.S2T_CMUX_FIXTURE_TREE_EXIT = ""
vim.env.S2T_CMUX_FIXTURE_FLASH_FAIL = ""
local function reset_log() vim.fn.delete(log_path) end
local function read_log()
  local out = {}
  for line in (support.read_file(log_path) or ""):gmatch("[^\n]+") do
    table.insert(out, vim.json.decode(line))
  end
  return out
end

vim.env.S2T_CMUX_FIXTURE_TREE_EXIT = "7"
local refused_res = await(function(cb)
  target.refresh(tab, { force = true, cli = fixture_cli }, cb)
end, 5000)
support.eq(refused_res.status, "error", "socket refused status error")
support.eq(refused_res.reason, "socket_refused", "socket refused reason")
vim.env.S2T_CMUX_FIXTURE_TREE_EXIT = ""

reset_log()
local preview_result = await(function(cb)
  target.preview(c1, { force = true, cli = fixture_cli, flash = true }, cb)
end, 5000)
support.eq(preview_result.status, "ok", "preview visible ok")
support.eq(preview_result.visible, true, "preview visible")
support.eq(preview_result.flashed, true, "preview flashed")
local calls = read_log()
local saw_tree, saw_flash = false, false
for _, call in ipairs(calls) do
  if call.args[1] == "--json" then saw_tree = true end
  if call.args[1] == "trigger-flash" then
    saw_flash = true
    local joined = table.concat(call.args, " ")
    support.truthy(joined:find(c1.workspace_id, 1, true) and joined:find(c1.surface_id, 1, true),
      "flash targets bound workspace/surface UUIDs")
  end
  support.truthy(call.args[1] ~= "focus-window" and call.args[1] ~= "select-workspace"
    and call.args[1] ~= "focus-pane" and call.args[1] ~= "focus-surface",
    "no focus-changing cmux command")
end
support.truthy(saw_tree and saw_flash, "fixture saw tree and trigger-flash")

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
  support.truthy(call.args[1] ~= "trigger-flash", "hidden target produced no flash command")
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
