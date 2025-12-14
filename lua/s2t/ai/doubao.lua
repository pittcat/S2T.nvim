local fs = require("s2t.util.fs")
local log = require("s2t.util.log")
local jobs = require("s2t.core.jobs")
local uuid = require("s2t.util.uuid")

local M = {}

local function resolve_bridge_script(cfg)
  local matches = vim.api.nvim_get_runtime_file(cfg.bridge.script, false)
  if matches and matches[1] then
    return matches[1]
  end
  if fs.exists(cfg.bridge.script) then
    return cfg.bridge.script
  end
  return nil
end

function M.transcribe_wav(wav_path, opts)
  opts = opts or {}

  local cfg = require("s2t.config").get()

  local app_key = (cfg.doubao and cfg.doubao.app_key) or nil
  local access_key = (cfg.doubao and cfg.doubao.access_key) or nil
  if not app_key or not access_key then
    error(
      string.format(
        "Doubao credentials not configured. Edit %s via :S2TConfig (or set env S2T_DOUBAO_APP_KEY/S2T_DOUBAO_ACCESS_KEY).",
        cfg.paths and cfg.paths.credentials_file or "credentials.json"
      )
    )
  end

  local script_path = resolve_bridge_script(cfg)
  if not script_path then
    error(string.format("Doubao bridge script not found: %s", cfg.bridge.script))
  end

  if vim.fn.executable(cfg.bridge.python) ~= 1 then
    error(string.format("Python executable not found: %s", cfg.bridge.python))
  end

  local request_id = uuid.v4()
  log.trace("Doubao", "transcribe_wav", {
    wav = wav_path,
    has_app_key = app_key ~= nil,
    has_access_key = access_key ~= nil,
    request_id = request_id,
    python = cfg.bridge.python,
    script = script_path,
    language = cfg.doubao.language,
  })
  local args = {
    script_path,
    "--url",
    cfg.doubao.url,
    "--resource-id",
    cfg.doubao.resource_id,
    "--app-key",
    app_key,
    "--access-key",
    access_key,
    "--request-id",
    request_id,
    "--wav",
    wav_path,
    "--segment-ms",
    tostring(cfg.audio.segment_duration_ms or 200),
  }

  if cfg.doubao.language and cfg.doubao.language ~= "" then
    table.insert(args, "--language")
    table.insert(args, cfg.doubao.language)
  end

  if cfg.doubao.enable_itn == false then
    table.insert(args, "--disable-itn")
  end
  if cfg.doubao.enable_punctuation == false then
    table.insert(args, "--disable-punc")
  end

  log.info("Doubao", "starting bridge transcription", { wav = wav_path, request_id = request_id })

  local final_received = false

  local job = jobs.spawn(cfg.bridge.python, args, {
    on_stdout_line = function(line)
      local ok, obj = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
      if not ok or type(obj) ~= "table" then
        log.debug("Doubao", "non-json stdout", { line = line })
        return
      end

      if obj.type == "status" then
        if opts.on_status and obj.message then
          opts.on_status(obj.message)
        end
        return
      end

      if obj.type == "partial" and obj.text then
        if opts.on_partial then
          opts.on_partial(obj.text)
        end
        return
      end

      if obj.type == "final" and obj.text then
        final_received = true
        if opts.on_final then
          opts.on_final(obj.text, obj.metadata)
        end
        return
      end

      if obj.type == "error" and obj.message then
        if opts.on_error then
          opts.on_error(obj.message)
        end
        return
      end
    end,
    on_stderr_line = function(line)
      log.debug("Doubao", "bridge stderr", { line = line })
    end,
    on_exit = function(code, signal)
      log.debug("Doubao", "bridge exit", { code = code, signal = signal, request_id = request_id })
      if code ~= 0 and not final_received then
        local msg = string.format("Doubao bridge exited with code=%d signal=%d", code, signal)
        if opts.on_error then
          opts.on_error(msg)
        end
      end
    end,
  })

  return job
end

return M
