#!/usr/bin/env -S nvim --headless -u NONE -l
-- Offline cmux 2.x CLI fixture used by headless tests. It never talks to the
-- real cmux socket; every invocation is recorded to S2T_CMUX_FIXTURE_LOG if set.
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

local function emit(data)
  io.write(data)
  if data:sub(-1) ~= "\n" then
    io.write("\n")
  end
  io.flush()
  vim.cmd("qa!")
end

local joined = table.concat(args, " ")
local command = nil
if joined:find("session current snapshot", 1, true) then
  command = "snapshot"
elseif args[1] == "--json" and args[2] == "identify" then
  command = "identify"
elseif args[1] == "--json" and args[2] == "window" and args[3] == "list" then
  command = "window-list"
elseif args[1] == "--json" and args[2] == "workspace" and args[3] == "list" then
  command = "workspace-list"
elseif joined:find("action run triggerFlash", 1, true) then
  command = "action-flash"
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
    data = '{"workspaces":[],"screens":[],"panes":[],"tabs":[],"terminals":[]}'
  end
  return data
end

local function maybe_delay(delay_env)
  local delay = tonumber(os.getenv(delay_env) or "0") or 0
  if delay > 0 then
    vim.wait(delay)
  end
end

if command == "snapshot" then
  local exit_code = tonumber(os.getenv("S2T_CMUX_FIXTURE_SNAPSHOT_EXIT") or "0") or 0
  if exit_code ~= 0 then
    fail(os.getenv("S2T_CMUX_FIXTURE_SNAPSHOT_ERR") or "snapshot failed", exit_code)
  end
  maybe_delay("S2T_CMUX_FIXTURE_SNAPSHOT_DELAY_MS")
  emit(read_topology())
elseif command == "identify" then
  local exit_code = tonumber(os.getenv("S2T_CMUX_FIXTURE_IDENTIFY_EXIT") or "0") or 0
  if exit_code ~= 0 then
    fail(os.getenv("S2T_CMUX_FIXTURE_IDENTIFY_ERR") or "identify failed", exit_code)
  end
  local data = os.getenv("S2T_CMUX_FIXTURE_IDENTIFY")
  if not data or data == "" then
    data = '{"caller":{}}'
  end
  emit(data)
elseif command == "window-list" then
  local exit_code = tonumber(os.getenv("S2T_CMUX_FIXTURE_WINDOW_LIST_EXIT") or "0") or 0
  if exit_code ~= 0 then
    fail(os.getenv("S2T_CMUX_FIXTURE_WINDOW_LIST_ERR") or "window list failed", exit_code)
  end
  local data = os.getenv("S2T_CMUX_FIXTURE_WINDOW_LIST")
  if not data or data == "" then
    data = "[]"
  end
  emit(data)
elseif command == "workspace-list" then
  local exit_code = tonumber(os.getenv("S2T_CMUX_FIXTURE_WORKSPACE_LIST_EXIT") or "0") or 0
  if exit_code ~= 0 then
    fail(os.getenv("S2T_CMUX_FIXTURE_WORKSPACE_LIST_ERR") or "workspace list failed", exit_code)
  end
  local data = os.getenv("S2T_CMUX_FIXTURE_WORKSPACE_LIST")
  if not data or data == "" then
    data = "[]"
  end
  emit(data)
elseif command == "action-flash" then
  if os.getenv("S2T_CMUX_FIXTURE_FLASH_FAIL") == "1" then
    fail("flash failed", tonumber(os.getenv("S2T_CMUX_FIXTURE_FLASH_EXIT") or "2"))
  end
  maybe_delay("S2T_CMUX_FIXTURE_FLASH_DELAY_MS")
  if os.getenv("S2T_CMUX_FIXTURE_FLASH_RAN_FALSE") == "1" then
    emit('{"action":"triggerFlash","ran":false}')
  end
  emit('{"action":"triggerFlash","ran":true}')
else
  fail("unknown command", 1)
end
