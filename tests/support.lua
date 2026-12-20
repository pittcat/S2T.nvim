-- Shared offline test helpers. Tests must never touch user data or cloud services.
local M = {}

vim.env.S2T_CONFIG_TEST_ISOLATED = "1"

local root = vim.fn.tempname()
for _, sub in ipairs({ "logs", "audio" }) do
  vim.fn.mkdir(root .. "/" .. sub, "p")
end
M.root = root

function M.configure(opts)
  local baseline = {
    paths = {
      base_dir = root,
      config_file = root .. "/config.json",
      credentials_file = root .. "/credentials.json",
      history_file = root .. "/history.json",
      prompts_file = root .. "/prompts.json",
      audio_dir = root .. "/audio",
      logs_dir = root .. "/logs",
      log_file = root .. "/logs/s2t.log",
    },
    output = {
      cmux = {
        enabled = false,
        cli = root .. "/missing-cmux-cli",
        dispatch_timeout_ms = 300,
      },
      tmux = {
        enabled = false,
        local_enabled = true,
        socket = nil,
        dispatch_timeout_ms = 300,
        hosts = {},
      },
    },
    history = { max_items = 50 },
    memory = { mode = "off", data_dir = root .. "/memory" },
    system_notify = { enabled = false },
  }
  local merged = vim.tbl_deep_extend("force", baseline, opts or {})
  return require("s2t.config").setup(merged)
end

function M.wait(cond, timeout_ms)
  local ok = vim.wait(timeout_ms or 3000, function()
    return cond() == true
  end, 10)
  assert(ok, "timed out waiting for condition")
end

function M.eq(actual, expected, message)
  if not vim.deep_equal(actual, expected) then
    error(string.format("%s\nactual: %s\nexpected: %s", message or "values differ",
      vim.inspect(actual), vim.inspect(expected)), 2)
  end
end

function M.truthy(value, message)
  if not value then
    error(message or "expected truthy value", 2)
  end
end

function M.capture_notify()
  local notify = require("s2t.ui.notify")
  local messages = {}
  local original = { info = notify.info, warn = notify.warn, error = notify.error }
  notify.info = function(msg)
    table.insert(messages, { level = "info", msg = tostring(msg) })
  end
  notify.warn = function(msg)
    table.insert(messages, { level = "warn", msg = tostring(msg) })
  end
  notify.error = function(msg)
    table.insert(messages, { level = "error", msg = tostring(msg) })
  end
  local function restore()
    notify.info = original.info
    notify.warn = original.warn
    notify.error = original.error
  end
  return messages, restore
end

function M.ensure_nui()
  if pcall(require, "nui.popup") then
    return true
  end
  local candidates = {}
  if type(vim.env.S2T_TEST_NUI_PATH) == "string" and vim.env.S2T_TEST_NUI_PATH ~= "" then
    table.insert(candidates, vim.env.S2T_TEST_NUI_PATH)
  end
  table.insert(candidates, vim.fn.expand("~/.vim/plugged/nui.nvim"))
  table.insert(candidates, vim.fn.expand("~/.local/share/nvim/lazy/nui.nvim"))
  table.insert(candidates, vim.fn.expand("~/.local/share/nvim/plugged/nui.nvim"))
  table.insert(candidates, vim.fn.expand("~/.local/share/bob/plugged/nui.nvim"))
  for _, path in ipairs(candidates) do
    if type(path) == "string" and path ~= "" and vim.fn.isdirectory(path) == 1 then
      vim.opt.runtimepath:prepend(path)
      package.path = path .. "/lua/?.lua;" .. path .. "/lua/?/init.lua;" .. package.path
      if pcall(require, "nui.popup") then
        return true
      end
    end
  end
  return false
end

function M.write_file(path, content)
  local fd = assert(io.open(path, "w"))
  fd:write(content)
  fd:close()
end

function M.read_file(path)
  local fd = io.open(path, "r")
  if not fd then
    return nil
  end
  local data = fd:read("*a")
  fd:close()
  return data
end

return M
