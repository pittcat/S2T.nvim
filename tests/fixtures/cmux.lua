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

local command = nil
for _, arg in ipairs(args) do
  if arg == "tree" or arg == "trigger-flash" then
    command = arg
    break
  end
end

if command == "trigger-flash" then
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
elseif command == "tree" then
  local exit_code = tonumber(os.getenv("S2T_CMUX_FIXTURE_TREE_EXIT") or "0") or 0
  if exit_code ~= 0 then
    fail(os.getenv("S2T_CMUX_FIXTURE_TREE_ERR") or "tree failed", exit_code)
  end
  local delay = tonumber(os.getenv("S2T_CMUX_FIXTURE_TREE_DELAY_MS") or "0") or 0
  if delay > 0 then
    vim.wait(delay)
  end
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
  io.write(data)
  io.write("\n")
  io.flush()
  vim.cmd("qa!")
else
  fail("unknown command", 1)
end
