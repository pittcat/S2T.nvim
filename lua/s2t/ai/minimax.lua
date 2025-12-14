local fs = require("s2t.util.fs")
local log = require("s2t.util.log")
local jobs = require("s2t.core.jobs")

local M = {}

local function resolve_bridge_script()
  local matches = vim.api.nvim_get_runtime_file("lua/s2t/bridge/minimax_bridge.py", false)
  if matches and matches[1] then
    return matches[1]
  end
  if fs.exists("lua/s2t/bridge/minimax_bridge.py") then
    return "lua/s2t/bridge/minimax_bridge.py"
  end
  return nil
end

function M.process_text(text, options)
  options = options or {}

  local cfg = require("s2t.config").get()

  if not cfg.minimax or not cfg.minimax.enabled then
    error("MiniMax is disabled")
  end

  local api_key = cfg.minimax.api_key
  if not api_key or api_key == "" then
    error(
      string.format(
        "MiniMax API key not configured. Edit %s via :S2TConfig (or set env S2T_MINIMAX_API_KEY).",
        cfg.paths and cfg.paths.credentials_file or "credentials.json"
      )
    )
  end

  if vim.fn.executable(cfg.bridge.python) ~= 1 then
    error(string.format("Python executable not found: %s", cfg.bridge.python))
  end

  local script_path = resolve_bridge_script()
  if not script_path then
    error("MiniMax bridge script not found (lua/s2t/bridge/minimax_bridge.py)")
  end

  local task = options.task or "润色"
  local custom_prompt = options.custom_prompt
  local temperature = options.temperature or cfg.minimax.temperature or 0.7
  local max_tokens = options.max_tokens or cfg.minimax.max_tokens or 2048
  local model = cfg.minimax.model or "MiniMax-M2"
  local base_url = cfg.minimax.base_url or "https://api.minimaxi.com/anthropic"

  log.trace("MiniMax", "process_text", {
    text_len = #text,
    task = task,
    model = model,
    base_url = base_url,
    temperature = temperature,
    max_tokens = max_tokens,
    has_custom_prompt = custom_prompt ~= nil,
  })

  local args = {
    script_path,
    "--api-key",
    api_key,
    "--model",
    model,
    "--text",
    text,
    "--task",
    task,
    "--temperature",
    tostring(temperature),
    "--max-tokens",
    tostring(max_tokens),
  }

  if base_url and base_url ~= "" then
    table.insert(args, "--base-url")
    table.insert(args, base_url)
  end

  if custom_prompt and custom_prompt ~= "" then
    table.insert(args, "--custom-prompt")
    table.insert(args, custom_prompt)
  end

  log.info("MiniMax", "starting bridge processing", { task = task, text_len = #text })

  local started_at = (vim.uv or vim.loop).hrtime()

  local job = jobs.spawn(cfg.bridge.python, args, {
    on_stdout_line = function(line)
      local ok, obj = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
      if not ok or type(obj) ~= "table" then
        log.debug("MiniMax", "non-json stdout", { line = line })
        return
      end

      if obj.type == "status" then
        if options.on_status and obj.message then
          options.on_status(obj.message)
        end
        return
      end

      if obj.type == "partial" then
        if options.on_partial and obj.text then
          options.on_partial(obj.text)
        end
        return
      end

      if obj.type == "final" then
        local elapsed = ((vim.uv or vim.loop).hrtime() - started_at) / 1e9
        log.info("MiniMax", "success", {
          task = task,
          text_len = #text,
          result_len = obj.text and #obj.text or 0,
          seconds = elapsed,
          metadata = obj.metadata,
        })

        if options.on_success then
          options.on_success({
            original_text = text,
            output_text = obj.text,
            task = task,
            model = model,
            timestamp = os.time(),
            metadata = obj.metadata,
          })
        end
        return
      end

      if obj.type == "error" then
        local elapsed = ((vim.uv or vim.loop).hrtime() - started_at) / 1e9
        log.error("MiniMax", "bridge error", { task = task, seconds = elapsed, error = obj.message })
        if options.on_error then
          options.on_error(obj.message)
        end
        return
      end
    end,

    on_stderr_line = function(line)
      log.debug("MiniMax", "stderr", { line = line })
    end,

    on_exit = function(code)
      local elapsed = ((vim.uv or vim.loop).hrtime() - started_at) / 1e9
      if code ~= 0 then
        log.error("MiniMax", "bridge exited with error", { task = task, code = code, seconds = elapsed })
        if options.on_error then
          options.on_error(string.format("MiniMax bridge exited with code %d", code))
        end
      end
    end,
  })

  return job
end

return M
