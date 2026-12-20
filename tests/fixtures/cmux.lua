#!/usr/bin/env -S nvim --headless -u NONE -l
-- Offline cmux CLI fixture used by headless tests. It never talks to the real
-- cmux socket; every invocation is recorded to S2T_CMUX_FIXTURE_LOG if set.
local args = _G.arg or {}
local log_path = os.getenv("S2T_CMUX_FIXTURE_LOG")
if log_path and log_path ~= "" then
  local fd = io.open(log_path, "a")
  if fd then
    local logged = {}
    local i = 1
    while args[i] ~= nil do
      logged[#logged + 1] = args[i]
      i = i + 1
    end
    fd:write(vim.json.encode({ args = logged }) .. "\n")
    fd:close()
  end
end

local function fail(message, code)
  io.stderr:write((message or "error") .. "\n")
  io.stderr:flush()
  vim.cmd("cquit " .. tostring(code or 1))
end

local v2 = os.getenv("S2T_CMUX_FIXTURE_V2") == "1"
local joined = table.concat(args, " ")
local command = nil
if joined:find("tree", 1, true) then
  command = "tree"
elseif joined:find("trigger-flash", 1, true) then
  command = "trigger-flash"
elseif joined:find("triggerFlash", 1, true) then
  command = "action-flash"
elseif joined:find("snapshot", 1, true) then
  command = "snapshot"
elseif args[1] == "--json" and args[2] == "identify" then
  command = "identify"
end

local function usage_invalid(scope)
  fail(vim.json.encode({
    code = "usage.invalid",
    details = {},
    message = string.format("unknown resource scope \"%s\".", scope),
    retryable = false,
  }), 2)
end

local function read_topology()
  local data = os.getenv("S2T_CMUX_FIXTURE_TOPOLOGY")
  local file = os.getenv("S2T_CMUX_FIXTURE_TOPOLOGY_FILE")
  if (not data or data == "") and file and file ~= "" then
    local fd = io.open(file, "r")
    if fd then
      data = fd:read("*a")
      fd:close()
    end
  end
  if not data then
    data = '{"windows":[],"caller":{},"active":{}}'
  end
  return data
end

if command == "trigger-flash" then
  if v2 then
    usage_invalid("trigger-flash")
  end
  if os.getenv("S2T_CMUX_FIXTURE_FLASH_FAIL") == "1" then
    fail("flash failed", tonumber(os.getenv("S2T_CMUX_FIXTURE_FLASH_EXIT") or "2"))
  end
  local delay = tonumber(os.getenv("S2T_CMUX_FIXTURE_FLASH_DELAY_MS") or "0") or 0
  if delay > 0 then
    vim.wait(delay)
  end
  io.write("OK\n")
  io.flush()
  vim.cmd("qa!")
elseif command == "action-flash" then
  if not v2 then
    fail("unknown command", 1)
  end
  if os.getenv("S2T_CMUX_FIXTURE_FLASH_FAIL") == "1" then
    fail("flash failed", tonumber(os.getenv("S2T_CMUX_FIXTURE_FLASH_EXIT") or "2"))
  end
  io.write('{"action":"triggerFlash","ran":true}\n')
  io.flush()
  vim.cmd("qa!")
elseif command == "tree" then
  if v2 then
    usage_invalid("tree")
  end
  local exit_code = tonumber(os.getenv("S2T_CMUX_FIXTURE_TREE_EXIT") or "0") or 0
  if exit_code ~= 0 then
    fail(os.getenv("S2T_CMUX_FIXTURE_TREE_ERR") or "tree failed", exit_code)
  end
  local delay = tonumber(os.getenv("S2T_CMUX_FIXTURE_TREE_DELAY_MS") or "0") or 0
  if delay > 0 then
    vim.wait(delay)
  end
  io.write(read_topology())
  io.write("\n")
  io.flush()
  vim.cmd("qa!")
elseif command == "snapshot" then
  if not v2 then
    fail("unknown command", 1)
  end
  local exit_code = tonumber(os.getenv("S2T_CMUX_FIXTURE_SNAPSHOT_EXIT") or "0") or 0
  if exit_code ~= 0 then
    fail(os.getenv("S2T_CMUX_FIXTURE_SNAPSHOT_ERR") or "snapshot failed", exit_code)
  end
  io.write(read_topology())
  io.write("\n")
  io.flush()
  vim.cmd("qa!")
elseif command == "identify" then
  if not v2 then
    fail("unknown command", 1)
  end
  local data = os.getenv("S2T_CMUX_FIXTURE_IDENTIFY")
  if not data or data == "" then
    data = '{"caller":{}}'
  end
  io.write(data)
  io.write("\n")
  io.flush()
  vim.cmd("qa!")
else
  fail("unknown command", 1)
end
