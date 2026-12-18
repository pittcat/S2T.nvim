-- Minimal loopback HTTP + protocol-v2 request signing helpers for the Claude receiver.
-- Uses raw uv TCP (no curl/shell), vim.fn.sha256 for HMAC-SHA256, and never logs secrets.
local uv = vim.uv or vim.loop

local M = {}

local function hex_to_bin(hex)
  return (hex:gsub("..", function(cc)
    return string.char(tonumber(cc, 16))
  end))
end

local function hmac_sha256_hex(key, message)
  if #key > 64 then
    key = hex_to_bin(vim.fn.sha256(key))
  end
  if #key < 64 then
    key = key .. string.rep("\0", 64 - #key)
  end
  local ipad, opad = {}, {}
  for i = 1, 64 do
    local b = key:byte(i)
    ipad[i] = string.char(bit.bxor(b, 0x36))
    opad[i] = string.char(bit.bxor(b, 0x5c))
  end
  local inner_hex = vim.fn.sha256(table.concat(ipad) .. message)
  local inner_bin = hex_to_bin(inner_hex)
  return vim.fn.sha256(table.concat(opad) .. inner_bin)
end

M.hmac_sha256_hex = hmac_sha256_hex

function M.sha256_hex(text)
  return vim.fn.sha256(text)
end

function M.random_hex(bytes)
  local raw = nil
  local ok, fd = pcall(uv.fs_open, "/dev/urandom", "r", 0)
  if ok and fd then
    local data = uv.fs_read(fd, bytes or 16, 0)
    uv.fs_close(fd)
    if data and #data >= (bytes or 16) then
      raw = data:sub(1, bytes or 16)
    end
  end
  if not raw then
    local seed = table.concat({
      tostring(uv.hrtime()),
      tostring(os.time()),
      tostring({}),
      tostring(math.random(1, 2147483647)),
    }, ":")
    raw = hex_to_bin(vim.fn.sha256(seed)):sub(1, bytes or 16)
  end
  return (raw:gsub(".", function(c)
    return string.format("%02x", c:byte())
  end))
end

function M.proof(secret, challenge)
  return hmac_sha256_hex(tostring(secret or ""), "s2t-health-v2\n" .. tostring(challenge or ""))
end

function M.conn_proof(secret, challenge)
  return hmac_sha256_hex(tostring(secret or ""), "s2t-conn-v2\n" .. tostring(challenge or ""))
end

function M.parse_loopback(url)
  local host, port = tostring(url or ""):match("^http://([^/:]+):(%d+)/*$")
  if not host or (host ~= "127.0.0.1" and host ~= "localhost") then
    return nil
  end
  port = tonumber(port)
  if not port or port < 1 or port > 65535 then
    return nil
  end
  return host, port
end

function M.encode_body(payload)
  if payload == nil then
    return "{}"
  end
  if type(payload) == "table" and next(payload) == nil then
    return "{}"
  end
  return vim.json.encode(payload)
end

function M.sign(method, path, payload, role, secret, key_id, opts)
  opts = opts or {}
  local raw = opts.raw_body
  if raw == nil then
    raw = M.encode_body(payload)
  end
  local nonce = opts.nonce or M.random_hex(16)
  local ts = opts.ts or tostring(os.time() * 1000)
  local canonical = table.concat({
    "s2t-receiver-v2",
    string.upper(method),
    path,
    role,
    nonce,
    ts,
    vim.fn.sha256(raw),
  }, "\n")
  local mac = hmac_sha256_hex(tostring(secret or ""), canonical)
  local headers = {
    ["Content-Type"] = "application/json",
    ["X-S2T-Protocol"] = "2",
    ["X-S2T-Role"] = role,
    ["X-S2T-Nonce"] = nonce,
    ["X-S2T-Ts"] = ts,
    ["X-S2T-Mac"] = mac,
  }
  if key_id and key_id ~= "" then
    headers["X-S2T-Key"] = key_id
  end
  return raw, headers
end

local function parse_response(raw)
  local head, rest = raw:match("^(.-)\r\n\r\n(.*)$")
  if not head then
    return nil, nil
  end
  local status = tonumber(head:match("^HTTP/%d%.%d%s+(%d+)"))
  if not status then
    return nil, nil
  end
  local data = nil
  if rest and rest ~= "" then
    local ok, decoded = pcall(vim.json.decode, rest)
    if ok and type(decoded) == "table" then
      data = decoded
    end
  end
  return status, data
end

--- Raw HTTP request over loopback.
---@param opts table { url?, host?, port?, method?, path?, headers?, body?, timeout_ms?, cb }
function M.request(opts, cb)
  cb = cb or function() end
  opts = opts or {}
  local host, port
  if opts.url then
    host, port = M.parse_loopback(opts.url)
  else
    host, port = opts.host, tonumber(opts.port)
    if host ~= "127.0.0.1" and host ~= "localhost" then
      host = nil
    end
  end
  if not host or not port then
    vim.schedule(function()
      cb({ transport_error = "invalid_url", definite = true, connected = false, wrote = false })
    end)
    return
  end
  local method = string.upper(opts.method or "GET")
  local path = opts.path or "/"
  local body = opts.body or ""
  local headers = opts.headers or {}
  local lines = {
    method .. " " .. path .. " HTTP/1.1",
    "Host: " .. host .. ":" .. tostring(port),
  }
  local has_connection = false
  for k, v in pairs(headers) do
    if tostring(k):lower() == "connection" then
      has_connection = true
    end
    table.insert(lines, tostring(k) .. ": " .. tostring(v))
  end
  if not has_connection then
    table.insert(lines, "Connection: close")
  end
  if type(body) == "string" and #body > 0 then
    table.insert(lines, "Content-Length: " .. tostring(#body))
  end
  table.insert(lines, "")
  table.insert(lines, body)
  local request_raw = table.concat(lines, "\r\n")
  local timeout_ms = tonumber(opts.timeout_ms) or 5000
  local started = uv.hrtime()

  local tcp = uv.new_tcp()
  local timer = uv.new_timer()
  local chunks = {}
  local finished = false
  local connected = false
  local wrote = false

  local function close_all()
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end
    if tcp and not tcp:is_closing() then
      pcall(tcp.read_stop, tcp)
      tcp:close()
    end
  end

  local function finish(result)
    if finished then
      return
    end
    finished = true
    close_all()
    result.connected = connected
    result.wrote = wrote
    result.elapsed_ms = math.floor((uv.hrtime() - started) / 1000000)
    vim.schedule(function()
      pcall(cb, result)
    end)
  end

  timer:start(timeout_ms, 0, function()
    local err
    if connected and wrote then
      err = "receipt_lost"
    elseif connected then
      err = "timeout"
    else
      err = "connect_timeout"
    end
    finish({
      transport_error = err,
      timeout = true,
      definite = not (connected and wrote),
      code = connected and wrote and "receipt_lost" or "hub_unavailable",
    })
  end)

  local ok_connect, connect_err = pcall(tcp.connect, tcp, host, port, function(err)
    if err then
      finish({ transport_error = "connect_failed", definite = true, code = "hub_unavailable" })
      return
    end
    connected = true
    local ok_write, write_err = pcall(tcp.write, tcp, request_raw, function(werr)
      if werr then
        finish({ transport_error = "write_failed", definite = false, code = "receipt_lost" })
      end
    end)
    if not ok_write then
      finish({
        transport_error = "write_failed",
        definite = false,
        code = "receipt_lost",
        detail = tostring(write_err),
      })
      return
    end
    wrote = true
    tcp:read_start(function(rerr, chunk)
      if rerr then
        finish({ transport_error = "read_failed", definite = false, code = "receipt_lost" })
        return
      end
      if chunk and chunk ~= "" then
        table.insert(chunks, chunk)
        return
      end
      local raw = table.concat(chunks)
      local status, data = parse_response(raw)
      if not status then
        finish({ transport_error = "invalid_response", definite = false, code = "receipt_lost" })
        return
      end
      finish({ http_status = status, status = status, data = data })
    end)
  end)
  if not ok_connect then
    finish({
      transport_error = "connect_failed",
      definite = true,
      code = "hub_unavailable",
      detail = tostring(connect_err),
    })
  end
end

--- Signed POST/GET request to a receiver hub.
---@param opts table { url, method?, path, payload?, role, secret, key_id?, timeout_ms?, raw_body?, body? }
function M.signed_request(opts, cb)
  opts = opts or {}
  cb = cb or function() end
  local method = string.upper(opts.method or "POST")
  local path = opts.path or "/request"
  local raw, headers = M.sign(
    method,
    path,
    opts.payload,
    opts.role,
    opts.secret,
    opts.key_id,
    { raw_body = opts.raw_body }
  )
  local body = opts.body
  if body == nil then
    body = (method == "POST") and raw or ""
  end
  M.request({
    url = opts.url,
    method = method,
    path = path,
    headers = headers,
    body = body,
    timeout_ms = opts.timeout_ms,
  }, cb)
end

local function parse_head_headers(raw)
  local head_end = raw:find("\r\n\r\n", 1, true)
  if not head_end then
    return nil, nil, nil
  end
  local head = raw:sub(1, head_end - 1)
  local rest = raw:sub(head_end + 4)
  local first, header_block = head:match("^([^\r\n]*)\r\n?(.*)$")
  if not first then
    return nil, nil, nil
  end
  local status = tonumber(first:match("^HTTP/%d%.%d%s+(%d+)"))
  if not status then
    return nil, nil, nil
  end
  local headers = {}
  for line in header_block:gmatch("[^\r\n]+") do
    local k, v = line:match("^([^:]+):%s*(.*)$")
    if k then
      headers[k:lower()] = v
    end
  end
  return status, headers, rest
end

--- POST with same-connection server proof via Expect: 100-continue.
--- The request body (which may contain prompt text) is only written after the
--- server proves possession of the control secret for our random challenge.
function M.request_with_server_proof(opts, cb)
  cb = cb or function() end
  opts = opts or {}
  local host, port = M.parse_loopback(opts.url)
  if not host or not port then
    vim.schedule(function()
      cb({ transport_error = "invalid_url", definite = true, connected = false, wrote = false })
    end)
    return
  end
  local method = string.upper(opts.method or "POST")
  local path = opts.path or "/request"
  local raw, headers = M.sign(method, path, opts.payload, opts.role, opts.secret, opts.key_id,
    { raw_body = opts.raw_body })
  local challenge = M.random_hex(16)
  local expected_proof = M.conn_proof(opts.secret, challenge)
  local header_lines = {
    method .. " " .. path .. " HTTP/1.1",
    "Host: " .. host .. ":" .. tostring(port),
    "Content-Length: " .. tostring(#raw),
    "Expect: 100-continue",
    "Connection: close",
    "X-S2T-Challenge: " .. challenge,
  }
  for k, v in pairs(headers) do
    if tostring(k):lower() ~= "connection" then
      table.insert(header_lines, tostring(k) .. ": " .. tostring(v))
    end
  end
  table.insert(header_lines, "")
  local header_raw = table.concat(header_lines, "\r\n") .. "\r\n"
  local timeout_ms = tonumber(opts.timeout_ms) or 5000
  local started = uv.hrtime()
  local tcp = uv.new_tcp()
  local timer = uv.new_timer()
  local chunks = {}
  local buf = ""
  local finished = false
  local connected = false
  local wrote = false
  local proof_ok = false
  local preflight_done = false

  local function close_all()
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end
    if tcp and not tcp:is_closing() then
      pcall(tcp.read_stop, tcp)
      tcp:close()
    end
  end

  local function finish(result)
    if finished then
      return
    end
    finished = true
    close_all()
    result.connected = connected
    result.wrote = wrote
    result.elapsed_ms = math.floor((uv.hrtime() - started) / 1000000)
    vim.schedule(function()
      pcall(cb, result)
    end)
  end

  timer:start(timeout_ms, 0, function()
    local err
    if connected and wrote then
      err = "receipt_lost"
    elseif connected then
      err = "timeout"
    else
      err = "connect_timeout"
    end
    finish({
      transport_error = err,
      timeout = true,
      definite = not (connected and wrote),
      code = connected and wrote and "receipt_lost" or "hub_unavailable",
    })
  end)

  local function consume_final(raw_response)
    local status, data = parse_response(raw_response)
    if not status then
      finish({ transport_error = "invalid_response", definite = false, code = "receipt_lost" })
      return
    end
    finish({ http_status = status, status = status, data = data })
  end

  local function on_chunk(chunk)
    if chunk and chunk ~= "" then
      if not preflight_done then
        buf = buf .. chunk
        local status, response_headers, rest = parse_head_headers(buf)
        if not status then
          if #buf > 16384 then
            finish({
              transport_error = "server_proof_failed",
              definite = true,
              code = "server_proof_failed",
              detail = "oversized_preflight_response",
            })
          end
          return
        end
        preflight_done = true
        local proof = response_headers and response_headers["x-s2t-proof"] or ""
        if status ~= 100 or proof ~= expected_proof then
          -- Close without ever writing the body/text.
          finish({
            transport_error = "server_proof_failed",
            definite = true,
            code = "server_proof_failed",
            detail = status ~= 100 and ("unexpected_status_" .. tostring(status)) or "proof_mismatch",
          })
          return
        end
        proof_ok = true
        buf = ""
        local ok_write = pcall(tcp.write, tcp, raw, function(werr)
          if werr then
            finish({ transport_error = "write_failed", definite = false, code = "receipt_lost" })
          end
        end)
        if not ok_write then
          finish({ transport_error = "write_failed", definite = false, code = "receipt_lost" })
          return
        end
        wrote = true
        if rest and rest ~= "" then
          chunks[#chunks + 1] = rest
        end
        return
      end
      chunks[#chunks + 1] = chunk
    elseif preflight_done and proof_ok then
      consume_final(table.concat(chunks))
    elseif not preflight_done then
      local status, response_headers = parse_head_headers(buf)
      if status then
        local proof = response_headers and response_headers["x-s2t-proof"] or ""
        if status ~= 100 or proof ~= expected_proof then
          finish({
            transport_error = "server_proof_failed",
            definite = true,
            code = "server_proof_failed",
            detail = "proof_mismatch_before_eof",
          })
        else
          finish({
            transport_error = "invalid_response",
            definite = true,
            code = "server_proof_failed",
            detail = "server_closed_after_preflight",
          })
        end
      else
        finish({
          transport_error = "server_proof_failed",
          definite = true,
          code = "server_proof_failed",
          detail = "connection_closed_before_proof",
        })
      end
    else
      finish({ transport_error = "invalid_response", definite = false, code = "receipt_lost" })
    end
  end

  local ok_connect, connect_err = pcall(tcp.connect, tcp, host, port, function(err)
    if err then
      finish({ transport_error = "connect_failed", definite = true, code = "hub_unavailable" })
      return
    end
    connected = true
    local ok_write, write_err = pcall(tcp.write, tcp, header_raw, function() end)
    if not ok_write then
      finish({
        transport_error = "write_failed",
        definite = true,
        code = "server_proof_failed",
        detail = tostring(write_err),
      })
      return
    end
    tcp:read_start(function(rerr, chunk)
      if rerr then
        if not wrote then
          finish({ transport_error = "server_proof_failed", definite = true, code = "server_proof_failed" })
        else
          finish({ transport_error = "read_failed", definite = false, code = "receipt_lost" })
        end
        return
      end
      on_chunk(chunk)
    end)
  end)
  if not ok_connect then
    finish({
      transport_error = "connect_failed",
      definite = true,
      code = "hub_unavailable",
      detail = tostring(connect_err),
    })
  end
end

return M
