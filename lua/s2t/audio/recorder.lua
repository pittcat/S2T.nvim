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

-- 读取 WAV 的采样峰值（0..1），用于检测「录音是静音」。
--
-- 背景：macOS 拒绝麦克风授权时，sox 不会报错，而是照常产出一个「有长度但全是零」的 WAV。
-- 豆包收到这种音频会返回 20000003 no valid speech，现象是"录音正常但转写永远失败"，
-- 且错误提示往往被静默吞掉。插件需要自己先检测，才能给出可诊断的提示。
--
-- 采样策略：取文件头、中、尾三段各 1 秒求最大值，避免"开头静音、后面才说话"被误判为静音。
-- Neovim 内置的 LuaJIT 未开启 5.2 兼容（string.unpack 不可用），这里手写小端解析
local function u16le(s, i)
  return (s:byte(i) or 0) + (s:byte(i + 1) or 0) * 256
end

local function u32le(s, i)
  return (s:byte(i) or 0)
    + (s:byte(i + 1) or 0) * 256
    + (s:byte(i + 2) or 0) * 65536
    + (s:byte(i + 3) or 0) * 16777216
end

local function i16le(s, i)
  local v = u16le(s, i)
  if v >= 32768 then
    return v - 65536
  end
  return v
end

function M.peak_level(path)
  local fd = uv.fs_open(path, "r", 420)
  if not fd then
    return nil
  end
  local stat = uv.fs_fstat(fd)
  local size = stat and stat.size or 0
  local head = uv.fs_read(fd, 128, 0) or ""

  if head:sub(1, 4) ~= "RIFF" or head:sub(9, 12) ~= "WAVE" then
    uv.fs_close(fd)
    return nil
  end

  local data_off, data_len, bits, channels = nil, nil, 16, 1
  -- WAV 结构: 1-4 "RIFF" | 5-8 size | 9-12 "WAVE" | 13-16 "fmt " | 17-20 size
  --           21-22 format | 23-24 channels | 25-28 rate | 29-32 byterate
  --           33-34 blockalign | 35-36 bits | 37-40 "data" | 41-44 size | 45+ data
  local pos = 13
  while pos + 8 <= #head do
    local id = head:sub(pos, pos + 3)
    local csize = u32le(head, pos + 4)
    if id == "fmt " and pos + 24 <= #head then
      channels = u16le(head, pos + 10)
      bits = u16le(head, pos + 22)
    elseif id == "data" then
      -- pos 是 1-based 字节索引，chunk 负载起始于第 pos+8 字节，
      -- 换成 uv.fs_read 用的 0-based 偏移需再减 1
      data_off = pos + 7
      data_len = csize
      break
    end
    pos = pos + 8 + csize + (csize % 2)
  end

  if not data_off or bits ~= 16 or channels < 1 then
    uv.fs_close(fd)
    return nil
  end

  local frame_bytes = 2 * channels
  local avail = data_len and data_len > 0 and math.min(data_len, size - data_off) or (size - data_off)
  if avail < frame_bytes then
    uv.fs_close(fd)
    return nil
  end

  local window = math.min(avail, 16000 * frame_bytes)
  local peak = 0
  local offsets = { 0, math.max(0, math.floor(avail / 2) - window), math.max(0, avail - window) }
  for _, off in ipairs(offsets) do
    local buf = uv.fs_read(fd, window, data_off + off) or ""
    for i = 1, #buf - 1, 2 do
      local s = i16le(buf, i)
      local a = s < 0 and -s or s
      if a > peak then
        peak = a
      end
    end
  end

  uv.fs_close(fd)
  return peak / 32768.0
end

function M.stop(recorder)
  if not recorder or not recorder.job then
    return
  end
  recorder.job.cancel("sigterm")
end

return M
