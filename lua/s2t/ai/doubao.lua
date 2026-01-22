local fs = require("s2t.util.fs")
local log = require("s2t.util.log")
local jobs = require("s2t.core.jobs")
local uuid = require("s2t.util.uuid")

local M = {}

-- 调试日志辅助函数
local function debug_log_available()
  local ok, _ = pcall(require, "s2t.util.debug_log")
  return ok
end

local function dlog(...)
  if debug_log_available() then
    local debug_log = require("s2t.util.debug_log")
    debug_log.info(...)
  end
end

local function dlog_debug(...)
  if debug_log_available() then
    local debug_log = require("s2t.util.debug_log")
    debug_log.debug(...)
  end
end

local function dlog_error(...)
  if debug_log_available() then
    local debug_log = require("s2t.util.debug_log")
    debug_log.error(...)
  end
end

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

  -- 初始化调试日志会话
  local request_id = uuid.v4()
  if debug_log_available() then
    local debug_log = require("s2t.util.debug_log")
    debug_log.init_session(request_id)
  end

  dlog("doubao.transcribe_wav", "========== 开始转录流程 ==========", {
    wav_path = wav_path,
    request_id = request_id,
  })

  -- 新版 REST API 使用单一 api_key，旧版 WebSocket 使用 app_key + access_key
  local api_key = (cfg.doubao and cfg.doubao.api_key) or nil
  local app_key = (cfg.doubao and cfg.doubao.app_key) or nil
  local access_key = (cfg.doubao and cfg.doubao.access_key) or nil

  dlog_debug("doubao.transcribe_wav", "检查凭证", {
    has_api_key = api_key ~= nil,
    api_key_len = api_key and #api_key or 0,
    has_app_key = app_key ~= nil,
    app_key_len = app_key and #app_key or 0,
    has_access_key = access_key ~= nil,
    access_key_len = access_key and #access_key or 0,
  })

  -- 优先使用新版 api_key，否则回退到旧版 app_key
  local effective_api_key = api_key or app_key
  if not effective_api_key then
    local err_msg = string.format(
      "Doubao credentials not configured. Edit %s via :S2TConfig (or set env S2T_DOUBAO_API_KEY).",
      cfg.paths and cfg.paths.credentials_file or "credentials.json"
    )
    dlog_error("doubao.transcribe_wav", "凭证未配置", { error = err_msg })
    error(err_msg)
  end

  local script_path = resolve_bridge_script(cfg)
  if not script_path then
    local err_msg = string.format("Doubao bridge script not found: %s", cfg.bridge.script)
    dlog_error("doubao.transcribe_wav", "桥接脚本未找到", { error = err_msg })
    error(err_msg)
  end

  if vim.fn.executable(cfg.bridge.python) ~= 1 then
    local err_msg = string.format("Python executable not found: %s", cfg.bridge.python)
    dlog_error("doubao.transcribe_wav", "Python 未找到", { error = err_msg })
    error(err_msg)
  end

  dlog("doubao.transcribe_wav", "配置验证通过", {
    python = cfg.bridge.python,
    script = script_path,
    url = cfg.doubao.url,
    resource_id = cfg.doubao.resource_id,
    language = cfg.doubao.language,
  })

  log.trace("Doubao", "transcribe_wav", {
    wav = wav_path,
    has_api_key = effective_api_key ~= nil,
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
    "--api-key",
    effective_api_key,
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
  dlog("doubao.transcribe_wav", "启动 Python 桥接进程", {
    python = cfg.bridge.python,
    args_count = #args,
  })

  local final_received = false
  local partial_count = 0

  local job = jobs.spawn(cfg.bridge.python, args, {
    on_stdout_line = function(line)
      local ok, obj = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
      if not ok or type(obj) ~= "table" then
        log.debug("Doubao", "non-json stdout", { line = line })
        dlog_debug("doubao.on_stdout", "非 JSON 输出", { line = line })
        return
      end

      dlog_debug("doubao.on_stdout", "收到 Bridge 输出", {
        type = obj.type,
        has_text = obj.text ~= nil,
        has_message = obj.message ~= nil,
      })

      if obj.type == "status" then
        dlog("doubao.on_stdout", "状态更新: " .. (obj.message or ""))
        if opts.on_status and obj.message then
          opts.on_status(obj.message)
        end
        return
      end

      if obj.type == "partial" and obj.text then
        partial_count = partial_count + 1
        dlog_debug("doubao.on_stdout", string.format("部分结果 #%d", partial_count), {
          text_len = #obj.text,
          preview = string.sub(obj.text, 1, 50),
        })
        if opts.on_partial then
          opts.on_partial(obj.text)
        end
        return
      end

      if obj.type == "final" and obj.text then
        final_received = true
        dlog("doubao.on_stdout", "收到最终结果", {
          text_len = #obj.text,
          metadata = obj.metadata,
          partial_count = partial_count,
        })
        if opts.on_final then
          opts.on_final(obj.text, obj.metadata)
        end
        return
      end

      if obj.type == "error" and obj.message then
        dlog_error("doubao.on_stdout", "收到错误", { message = obj.message })
        if opts.on_error then
          opts.on_error(obj.message)
        end
        return
      end
    end,
    on_stderr_line = function(line)
      log.debug("Doubao", "bridge stderr", { line = line })
      dlog_debug("doubao.on_stderr", "Bridge stderr", { line = line })
    end,
    on_exit = function(code, signal)
      log.debug("Doubao", "bridge exit", { code = code, signal = signal, request_id = request_id })
      dlog("doubao.on_exit", "Bridge 进程退出", {
        code = code,
        signal = signal,
        final_received = final_received,
        partial_count = partial_count,
      })

      if code ~= 0 and not final_received then
        local msg = string.format("Doubao bridge exited with code=%d signal=%d", code, signal)
        dlog_error("doubao.on_exit", "Bridge 异常退出", { message = msg })
        if opts.on_error then
          opts.on_error(msg)
        end
      end

      -- 结束调试日志会话
      if debug_log_available() then
        local debug_log = require("s2t.util.debug_log")
        debug_log.end_session(final_received, {
          exit_code = code,
          signal = signal,
          partial_count = partial_count,
        })
      end
    end,
  })

  return job
end

return M
