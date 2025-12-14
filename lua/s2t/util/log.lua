local fs = require("s2t.util.fs")
local uuid = require("s2t.util.uuid")

local M = {}

local levels = {
  TRACE = 10,
  DEBUG = 20,
  INFO = 30,
  WARN = 40,
  ERROR = 50,
}

local uv = vim.uv or vim.loop

local state = {
  prepared = false,
  log_file = nil,
  session_id = uuid.v4(),
}

local function now()
  return os.date("%Y-%m-%d %H:%M:%S")
end

local function is_debug_enabled(cfg)
  if cfg.debug and cfg.debug.flag_file and vim.fn.filereadable(cfg.debug.flag_file) == 1 then
    return true
  end
  return false
end

local function is_trace_enabled(cfg)
  if cfg.debug and cfg.debug.trace_flag_file and vim.fn.filereadable(cfg.debug.trace_flag_file) == 1 then
    return true
  end
  return false
end

local function prepare_log_file(cfg, reason, force)
  local path = cfg.paths and cfg.paths.log_file
  if not path then
    return
  end

  if not force and state.prepared and state.log_file == path then
    return
  end

  local ok_dir = pcall(fs.ensure_dir, cfg.paths.logs_dir)
  if not ok_dir then
    return
  end

  local header = {
    ts = now(),
    level = "INFO",
    component = "Logger",
    message = "S2T session start",
    data = {
      session_id = state.session_id,
      reason = reason or "auto",
      pid = uv.os_getpid and uv.os_getpid() or nil,
      nvim = vim.version and vim.version() or nil,
      log_file = path,
      debug_flag = cfg.debug and cfg.debug.flag_file or nil,
      trace_flag = cfg.debug and cfg.debug.trace_flag_file or nil,
    },
  }

  local ok_open, fd = pcall(io.open, path, "w")
  if not ok_open or not fd then
    return
  end
  fd:write(vim.json.encode(header) .. "\n")
  fd:close()
  fs.chmod(path, 384) -- 0600

  state.prepared = true
  state.log_file = path
end

local function should_log(cfg, level)
  if level >= levels.ERROR then
    return true
  end
  if is_trace_enabled(cfg) then
    return true
  end
  if not is_debug_enabled(cfg) then
    return false
  end
  local min_level = levels[(cfg.debug and cfg.debug.level) or "DEBUG"] or levels.DEBUG
  return level >= min_level
end

local function write(cfg, entry)
  local path = cfg.paths and cfg.paths.log_file
  if not path then
    return
  end
  prepare_log_file(cfg, "auto", false)
  fs.ensure_dir(cfg.paths.logs_dir)
  local line = vim.json.encode(entry) .. "\n"
  local ok, fd = pcall(io.open, path, "a")
  if not ok or not fd then
    return
  end
  fd:write(line)
  fd:close()
end

local function log_at(level_name, component, message, data)
  local cfg = require("s2t.config").get()
  local level = levels[level_name] or levels.INFO
  if not should_log(cfg, level) then
    return
  end
  write(cfg, {
    ts = now(),
    level = level_name,
    component = component,
    message = message,
    data = data,
  })
end

function M.trace(component, message, data)
  log_at("TRACE", component, message, data)
end

function M.debug(component, message, data)
  log_at("DEBUG", component, message, data)
end

function M.info(component, message, data)
  log_at("INFO", component, message, data)
end

function M.warn(component, message, data)
  log_at("WARN", component, message, data)
end

function M.error(component, message, data)
  log_at("ERROR", component, message, data)
end

function M.enable_debug()
  local cfg = require("s2t.config").get()
  local flag = cfg.debug and cfg.debug.flag_file or "/tmp/speech-to-text-debug.flag"
  fs.write_file(flag, "debug\n")
  prepare_log_file(cfg, "debug_on", true)
end

function M.disable_debug()
  local cfg = require("s2t.config").get()
  local flag = cfg.debug and cfg.debug.flag_file or "/tmp/speech-to-text-debug.flag"
  fs.unlink(flag)
end

function M.enable_trace()
  local cfg = require("s2t.config").get()
  local flag = cfg.debug and cfg.debug.trace_flag_file or "/tmp/speech-to-text-trace.flag"
  fs.write_file(flag, "trace\n")
  prepare_log_file(cfg, "trace_on", true)
end

function M.disable_trace()
  local cfg = require("s2t.config").get()
  local flag = cfg.debug and cfg.debug.trace_flag_file or "/tmp/speech-to-text-trace.flag"
  fs.unlink(flag)
end

function M.is_debug_enabled()
  local cfg = require("s2t.config").get()
  return is_debug_enabled(cfg)
end

function M.is_trace_enabled()
  local cfg = require("s2t.config").get()
  return is_trace_enabled(cfg)
end

return M
