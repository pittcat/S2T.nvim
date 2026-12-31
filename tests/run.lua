-- Run from the repository root. Never load the user's Neovim config.
vim.env.S2T_CONFIG_TEST_ISOLATED = "1"
local suites = {
  "tests/e2e/session_capabilities.lua",
  "tests/unit/target.lua",
  "tests/unit/cmux_v2.lua",
  "tests/unit/dispatch.lua",
  "tests/unit/tmux.lua",
  "tests/unit/memory_client.lua",
  "tests/unit/memory_experience.lua",
  "tests/integration/receiver.lua",
  "tests/integration/claude_adapter.lua",
  "tests/integration/receiver_manager.lua",
  "tests/integration/ssh.lua",
  "tests/integration/confirm.lua",
  "tests/integration/memory.lua",
  "tests/integration/memory_ui.lua",
  "tests/integration/codex_adapter.lua",
  "tests/integration/agent_extensions.lua",
  "tests/e2e/cmux.lua",
  "tests/integration/external.lua",
  "tests/polish_diagnostics_spec.lua",
  "tests/agent_spec.lua",
}
local failed = false
for _, path in ipairs(suites) do
  local ok, err = xpcall(function()
    dofile(path)
  end, debug.traceback)
  if not ok then
    failed = true
    print("FAIL " .. path .. "\n" .. err)
  end
end
if failed then
  vim.cmd("cquit 1")
end
vim.cmd("quitall!")
