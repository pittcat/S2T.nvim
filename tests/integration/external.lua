-- Runs the black-box/installation/go-race regression suites from the headless test entry.
local function run(cmd, cwd, timeout_ms)
  local ok_sys, proc = pcall(vim.system, cmd, { text = true, cwd = cwd, timeout = timeout_ms })
  if not ok_sys or not proc then
    return -1, "", tostring(proc)
  end
  local ok_wait, res = pcall(proc.wait, proc, timeout_ms)
  if not ok_wait or not res then
    return -1, "", "wait failed: " .. tostring(res)
  end
  return res.code or -1, res.stdout or "", res.stderr or ""
end

local root = vim.fn.getcwd()
local function expect_ok(label, cmd, timeout_ms)
  local code, stdout, stderr = run(cmd, root, timeout_ms)
  if code ~= 0 then
    error(string.format("%s failed (exit %s)\n%s\n%s", label, tostring(code), stdout, stderr))
  end
  if stdout ~= "" then
    vim.api.nvim_out_write(stdout)
  end
end

expect_ok("hub_contract.py", { "python3", "tests/integration/hub_contract.py" }, 240000)
expect_ok("plugin_js.py", { "python3", "tests/integration/plugin_js.py" }, 120000)
expect_ok("remote_helper.py", { "python3", "tests/integration/remote_helper.py" }, 120000)
expect_ok("plugin_deploy.py", { "python3", "tests/integration/plugin_deploy.py" }, 120000)
if vim.fn.executable("bun") == 1 then
  expect_ok("agent_extensions.ts", { "bun", "tests/integration/agent_extensions.ts" }, 120000)
else
  vim.api.nvim_out_write("SKIP agent_extensions.ts (bun not installed)\n")
end
expect_ok("claude_install.py --skip-real",
  { "python3", "tests/e2e/claude_install.py", "--skip-real" }, 180000)
if vim.fn.executable("go") == 1 then
  local code, stdout, stderr = run({ "go", "test", "-race", "./..." }, root .. "/receiver", 180000)
  if code ~= 0 then
    error(string.format("go test -race failed (exit %s)\n%s\n%s", tostring(code), stdout, stderr))
  end
  for line in stdout:gmatch("[^\r\n]+") do
    if line:find("^ok") or line:find("^PASS") then
      vim.api.nvim_out_write(line .. "\n")
    end
  end
else
  vim.api.nvim_out_write("SKIP go test -race (go not installed)\n")
end
print("PASS external contract suites")
