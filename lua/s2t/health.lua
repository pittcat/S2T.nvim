local M = {}

local function has_module(name)
  return pcall(require, name)
end

function M.check()
  local health = vim.health
  local cfg = require("s2t.config").get()
  local log = require("s2t.util.log")

  health.start("S2T.nvim")

  if vim.fn.has("nvim-0.10") == 1 then
    health.ok("Neovim version: " .. vim.version().major .. "." .. vim.version().minor .. "." .. vim.version().patch)
  else
    health.warn("Neovim 0.10+ recommended")
  end

  if vim.fn.executable("curl") == 1 then
    health.ok("curl found")
  else
    health.error("curl not found (required for DeepSeek)")
  end

  if cfg.audio.record_command then
    health.ok("audio.record_command configured")
  else
    if vim.fn.executable(cfg.audio.sox) == 1 then
      health.ok(string.format("sox found: %s", cfg.audio.sox))
    else
      health.error(string.format("sox not found: %s", cfg.audio.sox))
    end
  end

  if vim.fn.executable(cfg.bridge.python) == 1 then
    health.ok(string.format("python found: %s", cfg.bridge.python))
  else
    health.error(string.format("python not found: %s", cfg.bridge.python))
  end

  if has_module("fzf-lua") then
    health.ok("fzf-lua installed")
  else
    health.warn("fzf-lua not installed (history/dictionary/logs UI disabled)")
  end

  if has_module("nui.popup") and has_module("nui.layout") then
    health.ok("nui.nvim installed")
  else
    health.warn("nui.nvim not installed (floating UI disabled)")
  end

  if cfg.doubao.app_key and cfg.doubao.access_key then
    health.ok("Doubao credentials configured")
  else
    health.warn("Doubao credentials missing (run :S2TConfig)")
  end

  if cfg.deepseek.enabled then
    if cfg.deepseek.api_key then
      health.ok("DeepSeek API key configured")
    else
      health.warn("DeepSeek API key missing (run :S2TConfig)")
    end
  else
    health.info("DeepSeek disabled in config")
  end

  if cfg.minimax.enabled then
    if cfg.minimax.api_key then
      health.ok("MiniMax API key configured")
    else
      health.warn("MiniMax API key missing (run :S2TConfig)")
    end
  else
    health.info("MiniMax disabled in config")
  end

  if cfg.paths and cfg.paths.credentials_file then
    health.info("credentials.json: " .. cfg.paths.credentials_file)
  end

  if cfg.debug and cfg.debug.flag_file then
    health.info("debug flag: " .. cfg.debug.flag_file)
  end
  if cfg.debug and cfg.debug.trace_flag_file then
    health.info("trace flag: " .. cfg.debug.trace_flag_file)
  end
  if log.is_trace_enabled() then
    health.ok("trace logging enabled")
  elseif log.is_debug_enabled() then
    health.ok("debug logging enabled")
  else
    health.info("debug/trace logging disabled")
  end
end

return M
