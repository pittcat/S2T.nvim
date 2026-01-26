local log = require("s2t.util.log")

local M = {}

local last_sent = {}

local function is_macos()
  return vim.fn.has("mac") == 1
end

local function has_exec(bin)
  return vim.fn.executable(bin) == 1
end

local function escape_applescript(str)
  return tostring(str or ""):gsub("\\", "\\\\"):gsub('"', '\\"')
end

local function now_ms()
  local uv = vim.uv or vim.loop
  if uv and uv.hrtime then
    return uv.hrtime() / 1000000
  end
  return os.time() * 1000
end

local function macos_say(opts, text)
  if not (opts.speak and is_macos() and has_exec("say")) then
    return false
  end
  local args
  if opts.voice and opts.voice ~= "" then
    args = { "say", "-v", tostring(opts.voice), tostring(text) }
  else
    args = { "say", tostring(text) }
  end
  vim.fn.jobstart(args, { detach = true })
  return true
end

local function tn_notify(opts, title, message)
  if not (is_macos() and has_exec("terminal-notifier")) then
    return false
  end
  local tn = opts.terminal_notifier or {}
  local sound = opts.sound
  if sound == false then
    sound = nil
  end
  local args = {
    "terminal-notifier",
    "-message",
    tostring(message or ""),
    "-title",
    tostring(title or (opts.title_prefix or "S2T.nvim")),
    "-sender",
    tostring(tn.sender or "com.apple.Terminal"),
    "-group",
    tostring(tn.group or "s2t.nvim"),
    "-activate",
    tostring(tn.activate or "com.apple.Terminal"),
  }
  if sound then
    table.insert(args, "-sound")
    table.insert(args, tostring(sound))
  end
  if tn.ignore_dnd ~= false then
    table.insert(args, "-ignoreDnD")
  end
  local job = vim.fn.jobstart(args, {
    on_exit = function(_, code)
      if code ~= 0 then
        log.warn("Notify", "terminal-notifier exited", { code = code })
      end
    end,
    stdout_buffered = true,
    stderr_buffered = true,
  })
  return job and job > 0
end

local function osascript_notify(opts, title, message)
  if not (is_macos() and has_exec("osascript")) then
    return false
  end
  local sound = opts.sound
  if sound == false then
    sound = nil
  end
  local t = escape_applescript(title or (opts.title_prefix or "S2T.nvim"))
  local m = escape_applescript(message or "")
  local script
  if sound then
    local snd = escape_applescript(sound)
    script = string.format('display notification "%s" with title "%s" sound name "%s"', m, t, snd)
  else
    script = string.format('display notification "%s" with title "%s"', m, t)
  end
  local job = vim.fn.jobstart({ "osascript", "-e", script }, {
    on_exit = function(_, code)
      if code ~= 0 then
        log.warn("Notify", "osascript exited", { code = code })
      end
    end,
  })
  return job and job > 0
end

local function get_project_name()
  local cwd = vim.fn.getcwd()
  if cwd and cwd ~= "" then
    -- Extract basename from path
    local name = cwd:match("([^/]+)$") or cwd
    if name and name ~= "" then
      return name
    end
  end
  return nil
end

local function send_notification(opts, title, message, ok)
  local backend = (opts.backend or "terminal-notifier"):lower()
  local sent = false
  if backend == "terminal-notifier" then
    sent = tn_notify(opts, title, message)
    if not sent then
      sent = osascript_notify(opts, title, message)
    end
  elseif backend == "osascript" then
    sent = osascript_notify(opts, title, message)
    if not sent then
      sent = tn_notify(opts, title, message)
    end
  else
    sent = tn_notify(opts, title, message) or osascript_notify(opts, title, message)
  end

  if not sent then
    local level = ok and vim.log.levels.INFO or vim.log.levels.WARN
    vim.schedule(function()
      pcall(vim.notify, message, level, { title = title })
    end)
  end

  macos_say(opts, ok and "S2T transcription finished" or "S2T transcription failed")
end

--- Send system notification for transcription result.
--- @param ok boolean success flag
--- @param ctx table|nil additional context { path, error }
function M.transcription_result(ok, ctx)
  ctx = ctx or {}
  local cfg = require("s2t.config").get()

  -- 检查是否启用系统通知（仅支持 Lua 配置）
  if cfg.ui and cfg.ui.system_notify == false then
    return
  end

  local opts = cfg.system_notify or {}
  if opts.enabled == false then
    return
  end

  local key = "transcription:" .. (ctx.path or "__default__")
  local now = now_ms()
  local prev = last_sent[key]
  if prev and ok and prev.ok and (now - prev.ts < 30000) then
    return
  end

  local title = opts.title_prefix or "S2T.nvim"
  local project_name = get_project_name()
  local message
  if ok then
    if project_name then
      message = string.format("S2T transcription completed (%s)", project_name)
    else
      message = "S2T transcription completed"
    end
  else
    local err_msg = ctx.error and tostring(ctx.error) or "Transcription failed"
    if project_name then
      message = string.format("S2T transcription failed: %s (%s)", err_msg, project_name)
    else
      message = "S2T transcription failed: " .. err_msg
    end
  end

  if opts.include_path and ctx.path then
    message = message .. "\n" .. tostring(ctx.path)
  end

  send_notification(opts, title, message, ok)
  last_sent[key] = { ok = ok, ts = now }
end

return M
