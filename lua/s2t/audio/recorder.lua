local fs = require("s2t.util.fs")
local log = require("s2t.util.log")
local uuid = require("s2t.util.uuid")
local jobs = require("s2t.core.jobs")

local uv = vim.uv or vim.loop

local M = {}

local function default_sox_args(cfg, output_path)
  local is_macos = vim.fn.has("mac") == 1
  if is_macos then
    return {
      "-q",
      "-t",
      "coreaudio",
      "default",
      "-b",
      tostring(cfg.audio.bit_depth),
      "-c",
      tostring(cfg.audio.channels),
      "-r",
      tostring(cfg.audio.sample_rate),
      "-e",
      cfg.audio.encoding,
      "-t",
      "wav",
      output_path,
    }
  end

  return {
    "-q",
    "-d",
    "-b",
    tostring(cfg.audio.bit_depth),
    "-c",
    tostring(cfg.audio.channels),
    "-r",
    tostring(cfg.audio.sample_rate),
    "-e",
    cfg.audio.encoding,
    "-t",
    "wav",
    output_path,
  }
end

local function build_record_command(cfg, output_path)
  if cfg.audio.record_command then
    if type(cfg.audio.record_command) == "string" then
      local cmdline = cfg.audio.record_command:gsub("%%output%%", output_path)
      return "sh", { "-lc", cmdline }
    end
    if type(cfg.audio.record_command) == "table" then
      local args = {}
      for _, part in ipairs(cfg.audio.record_command) do
        if part == "%output%" then
          table.insert(args, output_path)
        else
          table.insert(args, part)
        end
      end
      return args[1], vim.list_slice(args, 2)
    end
  end

  return cfg.audio.sox, default_sox_args(cfg, output_path)
end

local function generate_audio_path(cfg)
  fs.ensure_dir(cfg.paths.audio_dir)
  local ts = os.date("!%Y%m%dT%H%M%SZ")
  return fs.join(cfg.paths.audio_dir, string.format("recording-%s-%s.wav", ts, uuid.v4()))
end

function M.start()
  local cfg = require("s2t.config").get()

  if vim.fn.executable(cfg.audio.sox) ~= 1 and not cfg.audio.record_command then
    log.error("Recorder", "missing sox dependency", { sox = cfg.audio.sox })
    error(string.format("Missing recording dependency: %s", cfg.audio.sox))
  end

  local output_path = generate_audio_path(cfg)
  local cmd, args = build_record_command(cfg, output_path)

  log.info("Recorder", "starting recording", { cmd = cmd, output = output_path })
  log.trace("Recorder", "record command", { cmd = cmd, args = args })

  local rec = {
    job = nil,
    path = output_path,
    started_at = uv.hrtime(),
    stderr_lines = {},
    exit_code = nil,
    exit_signal = nil,
  }

  local job = jobs.spawn(cmd, args, {
    on_stderr_line = function(line)
      table.insert(rec.stderr_lines, line)
    end,
    on_exit = function(code, signal)
      rec.exit_code = code
      rec.exit_signal = signal
      log.debug("Recorder", "recording process exited", { code = code, signal = signal })
    end,
  })

  rec.job = job
  return rec
end

function M.stop(recorder)
  if not recorder or not recorder.job then
    return
  end
  recorder.job.cancel("sigterm")
end

return M
