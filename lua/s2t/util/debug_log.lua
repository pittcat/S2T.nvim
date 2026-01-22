-- 调试日志模块：写入项目根目录的 debug_log.txt
-- 遵循用户指定的调试日志规范

local M = {}

local uv = vim.uv or vim.loop

-- 固定的日志文件路径
local DEBUG_LOG_PATH = "/Users/pittcat/Dev/lua/S2T.nvim/debug_log.txt"

-- 会话状态
local state = {
  request_id = nil,
  session_started = false,
  start_time = nil,
}

-- 获取当前时间戳（毫秒级）
local function timestamp()
  local sec, usec = uv.gettimeofday()
  local ms = math.floor(usec / 1000)
  return os.date("%Y-%m-%d %H:%M:%S", sec) .. string.format(".%03d", ms)
end

-- 写入日志行
local function write_line(line)
  local fd = io.open(DEBUG_LOG_PATH, "a")
  if fd then
    fd:write(line .. "\n")
    fd:close()
  end
end

-- 格式化日志条目
local function format_entry(level, request_id, caller, message, data)
  local parts = { "[" .. timestamp() .. "]", "[" .. level .. "]" }
  
  if request_id then
    table.insert(parts, "[" .. request_id .. "]")
  end
  
  if caller then
    table.insert(parts, caller .. ":")
  end
  
  table.insert(parts, message)
  
  if data then
    if type(data) == "table" then
      local ok, json = pcall(vim.json.encode, data)
      if ok then
        table.insert(parts, "| " .. json)
      else
        table.insert(parts, "| " .. vim.inspect(data))
      end
    else
      table.insert(parts, "| " .. tostring(data))
    end
  end
  
  return table.concat(parts, " ")
end

-- 初始化新的调试会话（删除旧日志）
function M.init_session(request_id)
  -- 删除旧日志文件
  os.remove(DEBUG_LOG_PATH)
  
  state.request_id = request_id or ("req_" .. os.time())
  state.start_time = uv.hrtime()
  state.session_started = true
  
  -- 写入会话开始标记
  write_line("[" .. timestamp() .. "] [START] ========== 调试任务开始 ==========")
  
  -- 写入环境信息
  local env_info = {
    nvim_version = vim.version and tostring(vim.version()) or "unknown",
    platform = jit and jit.os or "unknown",
    cwd = vim.fn.getcwd(),
    pid = uv.os_getpid and uv.os_getpid() or "unknown",
  }
  write_line(format_entry("INFO", state.request_id, nil, "环境信息", env_info))
  
  return state.request_id
end

-- 结束调试会话
function M.end_session(success, summary)
  if not state.session_started then
    return
  end
  
  local elapsed = state.start_time and ((uv.hrtime() - state.start_time) / 1e9) or 0
  local status = success and "任务完成" or "任务失败"
  
  if summary then
    write_line(format_entry("INFO", state.request_id, nil, "总结", summary))
  end
  
  write_line(string.format("[%s] [END] [%s] ========== %s | 总耗时: %.3fs ==========",
    timestamp(), state.request_id or "", status, elapsed))
  
  state.session_started = false
end

-- 日志级别函数
function M.info(caller, message, data)
  write_line(format_entry("INFO", state.request_id, caller, message, data))
end

function M.debug(caller, message, data)
  write_line(format_entry("DEBUG", state.request_id, caller, message, data))
end

function M.warn(caller, message, data)
  write_line(format_entry("WARN", state.request_id, caller, message, data))
end

function M.error(caller, message, data)
  write_line(format_entry("ERROR", state.request_id, caller, message, data))
end

function M.trace(caller, message, data)
  write_line(format_entry("TRACE", state.request_id, caller, message, data))
end

-- 数据流日志
function M.data_flow(caller, input_desc, output_desc, data)
  local msg = string.format("数据流: %s → %s", input_desc, output_desc)
  write_line(format_entry("DEBUG", state.request_id, caller, msg, data))
end

-- 调用栈日志
function M.call_stack(caller, stack_trace)
  write_line(format_entry("DEBUG", state.request_id, caller, "调用栈: " .. stack_trace, nil))
end

-- API 请求日志
function M.api_request(caller, method, url, headers, body)
  local data = {
    method = method,
    url = url,
    headers = headers,
    body_size = body and #tostring(body) or 0,
  }
  write_line(format_entry("INFO", state.request_id, caller, "API 请求", data))
end

-- API 响应日志
function M.api_response(caller, status, headers, body, elapsed_ms)
  local data = {
    status = status,
    headers = headers,
    body_preview = body and string.sub(tostring(body), 1, 500) or nil,
    elapsed_ms = elapsed_ms,
  }
  write_line(format_entry("INFO", state.request_id, caller, "API 响应", data))
end

-- 获取当前 request_id
function M.get_request_id()
  return state.request_id
end

-- 设置 request_id（用于子模块）
function M.set_request_id(id)
  state.request_id = id
end

return M
