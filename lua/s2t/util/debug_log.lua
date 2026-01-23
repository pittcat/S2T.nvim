-- Debug log module disabled (no-op)
-- Keeps API surface to avoid breaking callers.

local M = {}

local state = {
  request_id = nil,
  session_started = false,
}

function M.init_session(request_id)
  state.request_id = request_id or ("req_" .. os.time())
  state.session_started = true
  return state.request_id
end

function M.end_session()
  state.session_started = false
end

function M.info()
end

function M.debug()
end

function M.warn()
end

function M.error()
end

function M.trace()
end

function M.data_flow()
end

function M.call_stack()
end

function M.api_request()
end

function M.api_response()
end

function M.get_request_id()
  return state.request_id
end

function M.set_request_id(id)
  state.request_id = id
end

return M
