local log = require("s2t.util.log")

local uv = vim.uv or vim.loop

local M = {}

local next_job_id = 0
local active = {}

local function split_lines(state, chunk)
  if not chunk or chunk == "" then
    return {}
  end
  state.buffer = (state.buffer or "") .. chunk
  local lines = {}
  while true do
    local nl = state.buffer:find("\n", 1, true)
    if not nl then
      break
    end
    local line = state.buffer:sub(1, nl - 1)
    state.buffer = state.buffer:sub(nl + 1)
    table.insert(lines, line)
  end
  return lines
end

local function flush_tail(state, cb)
  if not cb then
    return
  end
  local tail = state.buffer
  if tail and tail ~= "" then
    state.buffer = ""
    vim.schedule(function()
      cb(tail)
    end)
  end
end

local function close_handle(handle)
  if handle and not handle:is_closing() then
    handle:close()
  end
end

function M.spawn(cmd, args, opts)
  opts = opts or {}
  args = args or {}

  next_job_id = next_job_id + 1
  local job_id = next_job_id

  local stdout_pipe = uv.new_pipe(false)
  local stderr_pipe = uv.new_pipe(false)

  local stdout_state = {}
  local stderr_state = {}

  local handle, pid
  handle, pid = uv.spawn(cmd, {
    args = args,
    cwd = opts.cwd,
    env = opts.env,
    stdio = { nil, stdout_pipe, stderr_pipe },
  }, function(code, signal)
    flush_tail(stdout_state, opts.on_stdout_line)
    flush_tail(stderr_state, opts.on_stderr_line)
    close_handle(stdout_pipe)
    close_handle(stderr_pipe)
    close_handle(handle)

    active[job_id] = nil

    if opts.on_exit then
      vim.schedule(function()
        opts.on_exit(code, signal)
      end)
    end
  end)

  if not handle then
    close_handle(stdout_pipe)
    close_handle(stderr_pipe)
    error(string.format("Failed to spawn %s", cmd))
  end

  local job = {
    id = job_id,
    pid = pid,
    handle = handle,
    stdout = stdout_pipe,
    stderr = stderr_pipe,
    cancel = function(signal)
      signal = signal or "sigterm"
      if handle and not handle:is_closing() then
        pcall(handle.kill, handle, signal)
      end
    end,
  }

  active[job_id] = job

  if opts.on_stdout_line then
    stdout_pipe:read_start(function(err, chunk)
      if err then
        log.error("Jobs", "stdout read error", { err = err })
        return
      end
      for _, line in ipairs(split_lines(stdout_state, chunk)) do
        vim.schedule(function()
          opts.on_stdout_line(line)
        end)
      end
    end)
  else
    stdout_pipe:read_start(function() end)
  end

  if opts.on_stderr_line then
    stderr_pipe:read_start(function(err, chunk)
      if err then
        log.error("Jobs", "stderr read error", { err = err })
        return
      end
      for _, line in ipairs(split_lines(stderr_state, chunk)) do
        vim.schedule(function()
          opts.on_stderr_line(line)
        end)
      end
    end)
  else
    stderr_pipe:read_start(function() end)
  end

  return job
end

function M.cancel(job_id, signal)
  local job = active[job_id]
  if not job then
    return false
  end
  job.cancel(signal)
  return true
end

-- Neovim 退出时兜底：杀掉所有活跃子进程（sox/python bridge/curl），
-- 避免 uv.spawn 的子进程在 Neovim 退出后孤儿化继续运行
function M.shutdown_all(signal)
  signal = signal or "sigterm"
  for _, job in pairs(active) do
    pcall(job.cancel, signal)
  end
end

return M
