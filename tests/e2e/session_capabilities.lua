-- U1 contract experiment. No live terminal writes, even in probe mode.
local function check(actual, expected)
  assert(vim.deep_equal(actual, expected), vim.inspect(actual) .. " != " .. vim.inspect(expected))
end

local function run(requests)
  local lines = {}
  for _, req in ipairs(requests) do
    table.insert(lines, vim.json.encode(req))
  end
  local result = vim.system({ "python3", "tests/fixtures/receiver.py" }, {
    stdin = table.concat(lines, "\n") .. "\n",
  }):wait(5000)
  assert(result.code == 0, result.stderr)
  local replies = {}
  for line in result.stdout:gmatch("[^\n]+") do
    table.insert(replies, (vim.json.decode(line)))
  end
  return replies
end

local inspect_a = { action = "inspect", surface = "a" }
local inspect_b = { action = "inspect", surface = "b" }
local text = [[中文 "quoted" \n
second line]]
local bytes = text:gsub(".", function(c) return ("%02x"):format(c:byte()) end)
local function send(action)
  return { surface = "b", session = "b", action = action, text = text }
end

for _, action in ipairs({ "fill", "submit" }) do
  local replies = run({ inspect_a, inspect_b, send(action), inspect_a, inspect_b })
  check(replies[1].title, replies[2].title)
  assert(replies[1].session ~= replies[2].session)
  check(replies[3].receipt, action)
  check(replies[4], replies[1])
  check(replies[5].events, { { action, bytes } })
  check(replies[5].draft, action == "fill" and text or "")
  for _, change in ipairs({
    { state = "exited" }, { session = "replacement" }, { draft = "keep" },
    { state = "busy" }, { state = "approval" }, { state = "unknown" },
  }) do
    change.surface, change.action = "b", "change"
    local result = run({ inspect_b, change, send(action), inspect_b })
    check(result[1].state, "idle")
    check(result[2].receipt, "rejected")
    check(result[3].events, {})
    check(result[3].draft, change.draft or "")
  end
  print("PASS simulated " .. action .. " + 6 state changes")
end

-- U1/U5: every verified Codex version is blocked for delivery; unknown versions
-- and missing thread mapping are refused separately. This is a negative check,
-- not a simulated pass.
local codex = require("s2t.output.codex")
assert(codex.probed_version == "0.179.0", "Codex evidence version")
assert(codex.supported == false and codex.fill_supported == false and codex.submit_supported == false,
  "Codex actions must stay disabled")
assert(codex.send_only_supported == false, "Codex send-only stays default-off/unimplemented")
local cap179 = codex.version_capabilities("0.179.0", { thread_mapping = true })
assert(cap179.code == "unsupported_channel" and cap179.fill == false and cap179.submit == false,
  "Codex 0.179.0 decision table")
assert(codex.version_capabilities("9.9.9", { thread_mapping = true }).code == "version_unverified",
  "unknown Codex version refused")
assert(codex.version_capabilities("0.179.0", { thread_mapping = false }).code == "missing_thread_mapping",
  "missing Codex thread mapping refused")
print("PASS Codex 0.179.0 blocked decision table and refusals")

if vim.env.S2T_CMUX_PROBE == "1" then
  local function query(args)
    local result = vim.system(args):wait(5000)
    assert(result.code == 0, "cmux probe blocked: " .. (result.stderr or "timeout"))
    return result.stdout
  end
  assert(query({ "cmux", "ping" }):lower():find("pong", 1, true), "unexpected ping response")
  local identify = vim.json.decode(query({ "cmux", "--json", "identify" }))
  assert(type(identify) == "table" and (identify.app ~= nil or identify.version ~= nil),
    "identify missing app/version identity")
  local snapshot = vim.json.decode(query({ "cmux", "--json", "session", "current", "snapshot" }))
  assert(type(snapshot) == "table" and type(snapshot.workspaces) == "table"
    and next(snapshot.workspaces) ~= nil, "empty cmux 2.x snapshot topology")
  local windows = vim.json.decode(query({ "cmux", "--json", "window", "list" }))
  assert(type(windows) == "table" and next(windows) ~= nil, "empty window list")
  print("PASS cmux 2.x identify/snapshot/window-list read-only probe")
else
  print("SKIP cmux (set S2T_CMUX_PROBE=1 for read-only checks)")
end
