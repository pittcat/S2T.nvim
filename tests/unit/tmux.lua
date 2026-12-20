local support = dofile("tests/support.lua")

support.configure({ output = { cmux = { enabled = false } } })

local tmux = require("s2t.output.tmux")
local target_mod = require("s2t.core.target")
local receiver_manager = require("s2t.output.receiver_manager")
local dispatch = require("s2t.output.dispatch")
target_mod.reset()
dispatch.reset()

local SOCKET = "/tmp/tmux-501/default"
local SERVER_PID = 4242
local START = "Mon Dec 19 10:00:00 2026"
local WORKDIR = vim.fn.getcwd()

local function row(fields)
  return table.concat(fields, "\t")
end

local panes_raw = table.concat({
  -- visible active pane
  row({ "%0", "ttys003", "$1", "@1", "5000", "work", "claude", "0", "0", "1", "1", "1", "claude", WORKDIR, "Claude Code" }),
  -- detached session
  row({ "%1", "ttys004", "$1", "@2", "5001", "work", "logs", "1", "0", "0", "0", "0", "bash", WORKDIR, "logs" }),
  -- non-active window in an attached session
  row({ "%2", "ttys005", "$2", "@3", "5002", "other", "edit", "0", "0", "1", "0", "1", "vim", WORKDIR, "edit" }),
  -- non-active pane in the active window
  row({ "%3", "ttys006", "$2", "@3", "5003", "other", "edit", "0", "1", "1", "1", "0", "sh", WORKDIR, "edit" }),
  -- same window linked into multiple sessions: appears twice, keep one row
  row({ "%4", "ttys007", "$4", "@9", "5004", "linked-b", "shared", "0", "0", "0", "0", "1", "claude", WORKDIR, "shared" }),
  row({ "%4", "ttys007", "$3", "@9", "5004", "linked-a", "shared", "1", "0", "1", "1", "1", "claude", WORKDIR, "shared" }),
}, "\n")

local state = assert(tmux.parse_state(SERVER_PID .. "\t" .. SOCKET, panes_raw, { server_start = START }))

local function location_for(pane_id)
  local pane = assert(state.panes[pane_id])
  return {
    type = "tmux",
    pane_id = pane.pane_id,
    tmux_session_id = pane.tmux_session_id,
    window_id = pane.window_id,
    pane_tty = pane.pane_tty,
    socket = SOCKET,
    server_pid = SERVER_PID,
    server_start = START,
  }
end

local function await(call, timeout)
  local done, result = false, nil
  call(function(res)
    result = res
    done = true
  end)
  support.wait(function() return done end, timeout or 3000)
  return result
end

-- 1. Parsing, visibility classification, linked-window dedupe and TTY normalization.
support.eq(#state.order, 5, "all unique panes enumerated")
support.eq(state.panes["%0"].visible, true, "active attached pane visible")
support.eq(state.panes["%0"].hidden_reason, nil, "visible pane no hidden reason")
support.eq(state.panes["%1"].visible, false, "detached pane hidden")
support.eq(state.panes["%1"].hidden_reason, "detached", "detached reason")
support.eq(state.panes["%2"].hidden_reason, "window_background", "inactive window reason")
support.eq(state.panes["%3"].hidden_reason, "pane_background", "inactive pane reason")
support.eq(state.panes["%4"].tmux_session_id, "$3", "linked window keeps attached session row")
support.eq(state.panes["%4"].attached, true, "linked window row attached")
support.eq(state.panes["%0"].pane_tty, "/dev/ttys003", "tty normalized")
support.eq(state.panes["%0"].cwd, WORKDIR, "pane current path parsed as cwd")
support.eq(state.panes["%0"].title, "Claude Code", "title parsed after current path column")
support.eq(tmux.normalize_tty("pts/4"), "/dev/pts/4", "linux pts tty normalized")
support.eq(tmux.normalize_tty("?"), "", "unknown tty rejected")
support.eq(tmux.normalize_tty("/dev/pts/9"), "/dev/pts/9", "absolute tty preserved")

-- 2. Binding resolution: identity across server generation, detached allowed, renamed labels.
local c0 = tmux.build_candidates(state, {
  hub_sessions = {}, local_sessions = {
    { agent = "claude", session_id = "s0", pid = 7000, tty = "/dev/ttys003" },
  },
})[1]
assert(c0, "candidate for visible pane built")
local binding0 = vim.tbl_extend("force", c0, { version = 3 })
local res0 = tmux.resolve_binding(state, binding0)
support.eq(res0.status, "ok", "visible binding resolves ok")
support.eq(res0.visible, true, "visible binding visible")
support.eq(res0.target.location.pane_id, "%0", "resolved location pane")
support.eq(res0.target.version, 3, "resolved target keeps version")
support.eq(res0.target.generation, nil, "resolved target keeps generation nil for local discovery")

local binding1 = vim.deepcopy(binding0)
binding1.location = location_for("%1")
binding1.pane_id = "%1"
local res1 = tmux.resolve_binding(state, binding1)
support.eq(res1.status, "ok", "detached binding resolves ok")
support.eq(res1.visible, false, "detached binding not visible")
support.eq(res1.reason, "detached", "detached reason preserved")
support.eq(res1.target.available, nil, "resolved target shape from pane")

local old_state = vim.deepcopy(state)
old_state.server_start = "Mon Dec 19 09:00:00 2026"
support.eq(tmux.resolve_binding(old_state, binding0).status, "identity_changed", "server start mismatch rejected")
support.eq(tmux.resolve_binding(old_state, binding0).reason, "server_generation_changed", "server generation reason")
local other_server = vim.deepcopy(state)
other_server.server_pid = 9999
support.eq(tmux.resolve_binding(other_server, binding0).status, "identity_changed", "server pid mismatch rejected")
support.eq(tmux.resolve_binding(other_server, binding0).reason, "server_changed", "server pid reason")
local removed = vim.deepcopy(state)
removed.panes["%0"] = nil
support.eq(tmux.resolve_binding(removed, binding0).status, "missing", "removed pane rejected")
support.eq(tmux.resolve_binding(removed, binding0).reason, "target_missing", "removed pane reason")

-- Pane moved to another window/session keeps pane identity but refreshes labels.
local moved = vim.deepcopy(state)
moved.panes["%0"] = vim.tbl_extend("force", moved.panes["%0"], {
  tmux_session_id = "$9", window_id = "@9", session_name = "renamed", window_name = "newwin",
})
local moved_res = tmux.resolve_binding(moved, binding0)
support.eq(moved_res.status, "ok", "moved pane still resolves")
support.truthy(moved_res.label:find("renamed", 1, true) ~= nil, "label refreshed after move")
support.truthy(moved_res.label:find("newwin", 1, true) ~= nil, "window title refreshed")
support.eq(moved_res.target.location.pane_id, "%0", "pane identity preserved after move")

-- 3. Candidate building with Hub sessions + local discovery.
local function hub_loc(pane_id)
  return location_for(pane_id)
end
local hub_sessions = {
  {
    session_id = "sess-hub-0", location = hub_loc("%0"), agent = "claude", generation = 5,
    actions = { "fill", "submit" }, live = true, name = "hub-zero", pid = 8000,
  },
  {
    session_id = "sess-hub-1", location = hub_loc("%1"), agent = "claude", generation = 6,
    actions = { "fill", "submit" }, live = true, name = "hub-one", pid = 8001,
  },
}
local local_sessions = {
  { agent = "claude", session_id = "sess-local-2", pid = 7002, status = "idle", tty = "/dev/ttys005", name = "local-two" },
  { agent = "claude", session_id = "sess-local-4", pid = 7004, status = "idle", tty = "/dev/ttys007", name = "local-four" },
}
local candidates = tmux.build_candidates(state, {
  hub_sessions = hub_sessions, local_sessions = local_sessions,
})
support.eq(#candidates, 4, "only panes with agent sessions are candidates")
local by_pane = {}
for _, c in ipairs(candidates) do by_pane[c.pane_id] = c end
support.truthy(by_pane["%0"] ~= nil and by_pane["%1"] ~= nil
  and by_pane["%2"] ~= nil and by_pane["%4"] ~= nil, "panes 0,1,2,4 represented")
support.eq(by_pane["%3"], nil, "empty pane has no candidate")
support.eq(by_pane["%0"].session_id, "sess-hub-0", "hub session mapped by location")
support.eq(by_pane["%0"].generation, 5, "hub generation carried")
support.eq(by_pane["%0"].location.server_start, START, "verified hub location carried")
support.eq(by_pane["%1"].visible, false, "detached candidate visible=false")
support.eq(by_pane["%1"].attached, false, "detached candidate attached=false")
support.eq(by_pane["%1"].available, true, "detached candidate remains selectable")
support.eq(by_pane["%2"].session_id, "sess-local-2", "local discovery mapped by tty")
support.eq(by_pane["%2"].source, "tmux", "local candidate source tmux")
support.eq(by_pane["%4"].session_id, "sess-local-4", "linked window local candidate single row")
support.truthy(by_pane["%4"].label:find("linked%-a") ~= nil, "linked window label uses attached session")

-- Hub-only non-Claude sessions (OMP/Pi) must still surface from Hub location even
-- when local Claude discovery has no matching tty entry.
local omp_hub_sessions = {
  {
    session_id = "sess-hub-omp", location = hub_loc("%3"), agent = "omp", generation = 7,
    actions = { "fill", "submit" }, live = true, pid = 8100,
  },
}
local omp_candidates = tmux.build_candidates(state, {
  hub_sessions = omp_hub_sessions, local_sessions = local_sessions,
})
local omp_by_pane = {}
for _, c in ipairs(omp_candidates) do omp_by_pane[c.pane_id] = c end
support.truthy(omp_by_pane["%3"] ~= nil, "hub-only omp candidate listed without local claude session")
support.eq(omp_by_pane["%3"].agent, "omp", "hub omp agent carried")
support.eq(omp_by_pane["%3"].session_id, "sess-hub-omp", "hub omp session mapped by location")

-- 4. Provider routing through target.list_candidates (tmux-only, no cmux CLI).
support.configure({
  output = {
    cmux = { enabled = false, cli = support.root .. "/missing-cmux-cli", dispatch_timeout_ms = 300 },
    tmux = { enabled = true, local_enabled = true, hosts = {}, dispatch_timeout_ms = 300 },
  },
})
local inspect_tmux = {
  status = "verified",
  capabilities = { "signed_auth", "long_poll", "drain", "challenge", "tmux_v1" },
  sessions = hub_sessions,
}
local list_res = await(function(cb)
  target_mod.list_candidates({
    tmux_state = state,
    local_sessions = local_sessions,
    receiver_inspect = inspect_tmux,
    force = true,
  }, cb)
end)
support.eq(list_res.ok, true, "tmux-only list ok")
support.eq(#list_res.candidates, 4, "tmux-only lists 4 candidates")
local listed = {}
for _, c in ipairs(list_res.candidates) do listed[c.pane_id] = c end
support.eq(listed["%0"].receiver_status, "connected", "visible candidate connected")
support.eq(listed["%0"].delivery_status, "connected", "visible candidate delivery ready")
support.eq(listed["%0"].actions.fill, true, "connection actions propagated")
support.eq(listed["%1"].receiver_status, "connected", "detached candidate connected")
support.eq(listed["%1"].delivery_status, "connected", "detached candidate delivery allowed")
support.eq(listed["%1"].receiver_ready, true, "detached candidate receiver_ready")
support.eq(listed["%2"].receiver_status, "unregistered", "local-only candidate unregistered")
support.eq(listed["%2"].receiver_ready, false, "local-only candidate not ready")

-- 4b. Context scope filtering: local tmux targets require the exact current
-- working directory (canonicalized), while unknown cwd or remote targets stay.
local scope_state = vim.deepcopy(state)
scope_state.panes["%0"].cwd = "/tmp/s2t-scope/project"
scope_state.panes["%1"].cwd = "/tmp/s2t-scope/project/"
scope_state.panes["%2"].cwd = "/tmp/s2t-scope/project/sub"
scope_state.panes["%4"].cwd = "/tmp/s2t-scope/other"
local scope_sessions = {}
for _, item in ipairs({ { "%0", "scope-0" }, { "%1", "scope-1" }, { "%2", "scope-2" }, { "%4", "scope-4" } }) do
  scope_sessions[#scope_sessions + 1] = {
    session_id = item[2], location = hub_loc(item[1]), agent = "claude",
    generation = 1, actions = { "fill", "submit" }, live = true,
  }
end
local scope_inspect = {
  status = "verified", capabilities = inspect_tmux.capabilities, sessions = scope_sessions,
}
local scope_opts = {
  force = true, tmux_state = scope_state, local_sessions = {},
  receiver_inspect = scope_inspect, current_cwd = "/tmp/s2t-scope/project",
}
local scoped_res = await(function(cb) target_mod.list_candidates(scope_opts, cb) end)
support.eq(scoped_res.ok, true, "scoped tmux list ok")
support.eq(#scoped_res.candidates, 2, "only exact current directory panes listed")
local scoped_panes = {}
for _, c in ipairs(scoped_res.candidates) do scoped_panes[c.pane_id] = true end
support.truthy(scoped_panes["%0"] == true, "same directory candidate kept")
support.truthy(scoped_panes["%1"] == true, "trailing slash normalized for directory match")
support.truthy(scoped_panes["%2"] ~= true, "subdirectory is not the same directory")
support.truthy(scoped_panes["%4"] ~= true, "other directory excluded")
support.eq(scoped_res.scope_hidden_count, 2, "out-of-scope tmux targets counted")
local scope_all_res = await(function(cb)
  target_mod.list_candidates(vim.tbl_extend("force", scope_opts, { target_scope = "all" }), cb)
end)
support.eq(#scope_all_res.candidates, 4, "target_scope=all lists every tmux candidate")
support.eq(scope_all_res.scope_hidden_count, 0, "target_scope=all hides nothing")

local unknown_state = vim.deepcopy(scope_state)
unknown_state.panes["%4"].cwd = nil
local unknown_res = await(function(cb)
  target_mod.list_candidates(vim.tbl_extend("force", scope_opts, { tmux_state = unknown_state }), cb)
end)
local unknown_panes = {}
for _, c in ipairs(unknown_res.candidates) do unknown_panes[c.pane_id] = true end
support.truthy(unknown_panes["%4"] == true, "unknown candidate cwd kept fail-open")
support.eq(unknown_res.scope_hidden_count, 1, "still hides proven out-of-scope candidates")

local override_state = vim.deepcopy(state)
override_state.panes["%0"].cwd = "/tmp/s2t-scope/other"
local override_res = await(function(cb)
  target_mod.list_candidates({
    force = true, tmux_state = override_state,
    local_sessions = {
      { agent = "claude", session_id = "local-override", tty = "/dev/ttys003",
        cwd = "/tmp/s2t-scope/project" },
    },
    receiver_inspect = { status = "verified", capabilities = inspect_tmux.capabilities, sessions = {} },
    current_cwd = "/tmp/s2t-scope/project",
  }, cb)
end)
support.eq(#override_res.candidates, 1, "session cwd overrides pane cwd for scope")
support.eq(override_res.candidates[1].pane_id, "%0", "session cwd match keeps candidate")

-- Canonical path comparison resolves symlinks.
local real_dir = support.root .. "/scope-real"
vim.fn.mkdir(real_dir, "p")
local link_dir = support.root .. "/scope-link"
pcall(vim.uv.fs_symlink, real_dir, link_dir)
local link_state = vim.deepcopy(scope_state)
link_state.panes["%0"].cwd = link_dir
link_state.panes["%1"].cwd = "/tmp/s2t-scope/other"
link_state.panes["%2"].cwd = "/tmp/s2t-scope/other"
link_state.panes["%4"].cwd = "/tmp/s2t-scope/other"
local link_res = await(function(cb)
  target_mod.list_candidates(vim.tbl_extend("force", scope_opts, {
    tmux_state = link_state, current_cwd = real_dir,
  }), cb)
end)
support.eq(#link_res.candidates, 1, "symlinked directory canonicalizes to same directory")
support.eq(link_res.candidates[1].pane_id, "%0", "symlink-resolved candidate kept")

-- Hub without tmux capability: blocked with explicit upgrade reason.
local old_hub_inspect = {
  status = "verified",
  capabilities = { "signed_auth", "long_poll", "drain", "challenge" },
  sessions = hub_sessions,
}
local old_ready = receiver_manager.readiness_for_target(old_hub_inspect, listed["%0"])
support.eq(old_ready.status, "capability_blocked", "old hub blocks tmux target")
support.eq(old_ready.reason, "hub_tmux_unsupported", "old hub tmux reason")
support.truthy(tostring(old_ready.next_step or ""):find("tmux", 1, true) ~= nil
  or tostring(old_ready.next_step or ""):find("更新", 1, true) ~= nil, "old hub upgrade hint present")
support.eq(receiver_manager.readiness_for_target(inspect_tmux, listed["%0"]).status, "connected",
  "tmux capability hub connects")

-- 5. Preview: visible pane flashes via non-focusing status message; detached is position-only; failures reported.
local script = support.root .. "/fake-tmux.sh"
local log_path = support.root .. "/fake-tmux.log"
support.write_file(script, [[#!/bin/sh
echo "$@" >> "$FAKE_LOG"
if [ -n "$FAKE_FAIL" ]; then
  echo "no current client" >&2
  exit 1
fi
exit 0
]])
vim.fn.system({ "chmod", "700", script })
vim.env.FAKE_LOG = log_path
vim.env.FAKE_FAIL = ""
vim.fn.delete(log_path)
local function read_log()
  return support.read_file(log_path) or ""
end
local preview_visible = await(function(cb)
  tmux.preview(c0, { state = state, tmux_bin = script, flash = true, timeout_ms = 3000 }, cb)
end)
support.eq(preview_visible.status, "ok", "visible preview ok")
support.eq(preview_visible.visible, true, "visible preview visible")
support.eq(preview_visible.flashed, true, "visible preview flashed")
local log_text = read_log()
support.truthy(log_text:find("display%-message %-t %%0"), "preview used status-line message on pane")
support.truthy(log_text:find("S2T 目标", 1, true) ~= nil, "hint contains position text")
for _, forbidden in ipairs({ "select%-window", "select%-pane", "select%-session", "switch%-client", "attach", "respawn" }) do
  support.truthy(log_text:find(forbidden) == nil, "preview did not issue focus-changing command " .. forbidden)
end

local detached_candidate = by_pane["%1"]
vim.fn.delete(log_path)
local preview_detached = await(function(cb)
  tmux.preview(detached_candidate, { state = state, tmux_bin = script, flash = true, timeout_ms = 3000 }, cb)
end)
support.eq(preview_detached.status, "ok", "detached preview ok")
support.eq(preview_detached.visible, false, "detached preview not visible")
support.eq(preview_detached.background, true, "detached preview background flag")
support.eq(preview_detached.reason, "detached", "detached preview reason")
support.eq(preview_detached.flashed, false, "detached preview no flash")
support.eq(read_log(), "", "detached preview issued no tmux hint command")

vim.env.FAKE_FAIL = "1"
local preview_fail = await(function(cb)
  tmux.preview(c0, { state = state, tmux_bin = script, flash = true, timeout_ms = 3000 }, cb)
end)
vim.env.FAKE_FAIL = ""
support.eq(preview_fail.status, "ok", "flash failure preview still ok")
support.eq(preview_fail.visible, true, "flash failure still visible")
support.eq(preview_fail.flashed, false, "flash failure reported not flashed")
support.eq(preview_fail.flash_failed, true, "flash_failed flag")
support.truthy(tostring(preview_fail.flash_error or ""):find("no current client", 1, true) ~= nil,
  "flash failure reason exposed")

-- 6. Revalidation against frozen snapshot and Hub inspect fixtures.
local function snapshot_from(candidate, overrides)
  local snap = vim.deepcopy(candidate)
  snap.version = 1
  snap.source = "tmux"
  snap.location = hub_loc(candidate.pane_id)
  snap.generation = overrides and overrides.generation or 5
  snap.agent = "claude"
  snap.session_id = overrides and overrides.session_id or "sess-hub-0"
  return snap
end
local snap0 = snapshot_from(by_pane["%0"])
local function inspect_with(sessions, caps)
  return {
    status = "verified",
    capabilities = caps or { "signed_auth", "long_poll", "drain", "challenge", "tmux_v1" },
    sessions = sessions,
  }
end
local live_session0 = {
  session_id = "sess-hub-0", location = hub_loc("%0"), agent = "claude", generation = 5,
  actions = { "fill", "submit" }, live = true,
}
local rev_ok = await(function(cb)
  tmux.revalidate(snap0, { state = state, receiver_inspect = inspect_with({ live_session0 }) }, cb)
end)
support.eq(rev_ok.ok, true, "tmux revalidate ok for unchanged binding")
support.eq(rev_ok.actions.fill, true, "revalidate returns fill action")
support.eq(rev_ok.generation, 5, "revalidate returns generation")

-- Detached pane passes revalidation too (background delivery allowed).
local snap1 = snapshot_from(by_pane["%1"], { session_id = "sess-hub-1", generation = 6 })
local live_session1 = {
  session_id = "sess-hub-1", location = hub_loc("%1"), agent = "claude", generation = 6,
  actions = { "fill", "submit" }, live = true,
}
local rev_detached = await(function(cb)
  tmux.revalidate(snap1, { state = state, receiver_inspect = inspect_with({ live_session1 }) }, cb)
end)
support.eq(rev_detached.ok, true, "detached tmux target revalidates ok")
local preview_detached_target = by_pane["%1"]
support.eq(preview_detached_target.visible, false, "detached target marked not visible")

-- Missing tmux capability -> capability_blocked with upgrade reason.
local rev_old = await(function(cb)
  tmux.revalidate(snap0, {
    state = state,
    receiver_inspect = inspect_with({ live_session0 }, { "signed_auth", "long_poll", "drain", "challenge" }),
  }, cb)
end)
support.eq(rev_old.ok, false, "old hub capability blocks revalidate")
support.eq(rev_old.status, "capability_blocked", "old hub revalidate status")
support.eq(rev_old.reason, "hub_tmux_unsupported", "old hub revalidate reason")

-- Shell takeover / client replacement: session replaced on same pane.
local replaced = vim.tbl_extend("force", live_session0, { session_id = "sess-replaced", generation = 7 })
local rev_replaced = await(function(cb)
  tmux.revalidate(snap0, { state = state, receiver_inspect = inspect_with({ replaced }) }, cb)
end)
support.eq(rev_replaced.ok, false, "replaced session rejected")
support.eq(rev_replaced.status, "identity_stale", "replaced status")
support.eq(rev_replaced.reason, "session_replaced", "replaced reason")

local gen_changed = vim.tbl_extend("force", live_session0, { generation = 99 })
local rev_gen = await(function(cb)
  tmux.revalidate(snap0, { state = state, receiver_inspect = inspect_with({ gen_changed }) }, cb)
end)
support.eq(rev_gen.ok, false, "generation change rejected")
support.eq(rev_gen.reason, "generation_changed", "generation change reason")

local moved_loc = vim.tbl_extend("force", live_session0, { location = hub_loc("%2") })
local rev_loc = await(function(cb)
  tmux.revalidate(snap0, { state = state, receiver_inspect = inspect_with({ moved_loc }) }, cb)
end)
support.eq(rev_loc.ok, false, "location mismatch rejected")
support.truthy(rev_loc.status == "unregistered" or rev_loc.status == "identity_stale", "location mismatch status")

local new_state = vim.deepcopy(state)
new_state.server_start = "Mon Dec 19 11:00:00 2026"
local rev_server = await(function(cb)
  tmux.revalidate(snap0, { state = new_state, receiver_inspect = inspect_with({ live_session0 }) }, cb)
end)
support.eq(rev_server.ok, false, "server generation change rejected")
support.eq(rev_server.status, "identity_changed", "server generation revalidate status")

-- 7. Mixed cmux + tmux nested dedupe: same receiving session appears once and prefers tmux.
local cmux = require("s2t.output.cmux")
local shared_snapshot = {
  workspaces = {
    { id = "ws-shared", index = 0, name = "Work", focused = false, extra = { key = "ws-shared" } },
  },
  screens = {
    { id = "screen-shared", workspace_id = "ws-shared", index = 0, focused = false,
      layout = {
        active_pane_id = "pane-1",
        zoomed_pane_id = nil,
        root = { kind = "leaf", pane_id = "pane-1", tab_ids = { "tab-self", "tab-cmux" },
          active_tab_id = "tab-self" },
      } },
  },
  panes = {
    { id = "pane-1", screen_id = "screen-shared", focused = false, zoomed = false },
  },
  tabs = {
    { id = "tab-self", index = 0, pane_id = "pane-1", content_id = "self-surface",
      content_kind = "terminal", name = "Neovim", focused = true },
    { id = "tab-cmux", index = 1, pane_id = "pane-1", content_id = "cmux-shared",
      content_kind = "terminal", name = "outer", focused = false },
  },
  terminals = {
    { id = "self-surface", tab_id = "tab-self", title = "Neovim" },
    { id = "cmux-shared", tab_id = "tab-cmux", title = "outer" },
  },
}
local shared_topology = {
  snapshot = shared_snapshot,
  identify = { caller = { terminal_id = "self-surface", workspace = "ws-shared" } },
  windows = {
    { id = "win-1", key_window = true, visible = true, workspace = "ws-shared",
      focused_pane = "pane-1", workspaces = { "ws-shared" } },
  },
}
local parsed_shared = assert(cmux.parse_topology(shared_topology))
support.configure({
  output = {
    cmux = { enabled = true, cli = support.root .. "/missing-cmux-cli", dispatch_timeout_ms = 300 },
    tmux = { enabled = true, local_enabled = true, hosts = {}, dispatch_timeout_ms = 300 },
  },
})
local shared_tmux_sessions = {
  {
    session_id = "sess-shared", location = hub_loc("%0"), agent = "claude", generation = 5,
    actions = { "fill", "submit" }, live = true,
  },
}
local nested_res = await(function(cb)
  target_mod.list_candidates({
    parsed = parsed_shared,
    sessions = { { agent = "claude", surface_id = "cmux-shared", session_id = "sess-shared", status = "idle" } },
    tmux_state = state,
    local_sessions = local_sessions,
    receiver_inspect = inspect_with(shared_tmux_sessions),
    force = true,
  }, cb)
end)
support.eq(nested_res.ok, true, "mixed list ok")
local shared_rows = {}
for _, c in ipairs(nested_res.candidates) do
  if c.session_id == "sess-shared" then shared_rows[#shared_rows + 1] = c end
end
support.eq(#shared_rows, 1, "nested session appears exactly once")
support.eq(shared_rows[1].source, "tmux", "nested session prefers tmux row")
local saw_cmux = false
for _, c in ipairs(nested_res.candidates) do
  if c.surface_id == "cmux-shared" then saw_cmux = true end
end
support.eq(saw_cmux, false, "outer cmux row suppressed for nested session")

-- Locale-independent ps start identity: zh_CN LANG must still yield C-locale ps output.
do
  local keys = { "LANG", "LC_ALL", "LC_TIME", "LC_CTYPE" }
  local saved = {}
  for _, k in ipairs(keys) do saved[k] = vim.env[k] end
  vim.env.LANG = "zh_CN.UTF-8"
  vim.env.LC_ALL = nil
  vim.env.LC_TIME = nil
  vim.env.LC_CTYPE = nil
  local start = tmux.server_start_for(vim.fn.getpid())
  for _, k in ipairs(keys) do vim.env[k] = saved[k] end
  support.truthy(type(start) == "string" and start ~= "", "server start observed for live pid")
  support.truthy(start:match("^[A-Z][a-z][a-z]%s+[A-Z][a-z][a-z]%s+%d+") ~= nil,
    "server start uses locale-independent C format")
end

-- Reset config for subsequent suites.
support.configure({
  output = {
    cmux = { enabled = false, dispatch_timeout_ms = 300 },
    tmux = { enabled = false, local_enabled = true, hosts = {}, dispatch_timeout_ms = 300 },
  },
})
target_mod.reset()
dispatch.reset()
print("PASS tmux unit suite")
