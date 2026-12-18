-- Helper process for cross-Neovim shared Hub tests (spawned by receiver_manager.lua).
-- Runs a real receiver_manager.ensure_ready in its own Neovim process and reports the hub PID.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local support = dofile("tests/support.lua")
local root = vim.env.S2T_HELPER_ROOT
local state = vim.env.S2T_HELPER_STATE
local output = vim.env.S2T_HELPER_OUTPUT
local stop_file = vim.env.S2T_HELPER_STOP_FILE
local recheck_output = vim.env.S2T_HELPER_RECHECK_OUTPUT
local wait_for_file = vim.env.S2T_HELPER_WAIT_FOR_FILE

support.configure({
  paths = { base_dir = root },
  output = {
    cmux = {
      enabled = true,
      dispatch_timeout_ms = 3000,
      claude_receiver = {
        state_file = state,
        backend = "python",
        auto_start = true,
        start_timeout_ms = 8000,
        probe_timeout_ms = 500,
        status_timeout_ms = 800,
      },
    },
  },
})

local manager = require("s2t.output.receiver_manager")

local function write_result(path, result)
  local payload = {
    ok = result and result.ok == true or false,
    backend = result and result.backend or nil,
    pid = result and result.health and result.health.pid or nil,
    started = result and result.started == true or false,
    verified = result and result.verified == true or false,
    error = result and result.error or nil,
    reason = result and result.reason or nil,
  }
  local f = assert(io.open(path, "w"))
  f:write(vim.json.encode(payload))
  f:close()
end

local function ensure(cb)
  local done, result = false, nil
  manager.ensure_ready(function(r)
    result = r
    done = true
  end)
  assert(vim.wait(12000, function() return done end, 20), "ensure_ready timeout")
  cb(result)
end

ensure(function(result)
  write_result(output, result)
  if wait_for_file and wait_for_file ~= "" then
    local deadline = vim.uv.now() + 10000
    while vim.fn.filereadable(wait_for_file) == 0 and vim.uv.now() < deadline do
      vim.wait(30)
    end
    ensure(function(recheck)
      write_result(recheck_output, recheck)
    end)
  end
end)

if stop_file and stop_file ~= "" then
  local deadline = vim.uv.now() + 12000
  while vim.fn.filereadable(stop_file) == 0 and vim.uv.now() < deadline do
    vim.wait(30)
  end
end
vim.cmd("quitall!")
