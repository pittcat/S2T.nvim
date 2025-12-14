local M = {}

local uv = vim.uv or vim.loop

function M.join(...)
  local parts = { ... }
  local path = table.concat(parts, "/")
  path = path:gsub("//+", "/")
  return path
end

function M.ensure_dir(dir)
  if not dir or dir == "" then
    return
  end
  vim.fn.mkdir(dir, "p")
end

function M.read_file(path)
  local fd = uv.fs_open(path, "r", 420)
  if not fd then
    return nil
  end
  local stat = uv.fs_fstat(fd)
  if not stat then
    uv.fs_close(fd)
    return nil
  end
  local data = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  return data
end

function M.write_file(path, content)
  local dir = vim.fn.fnamemodify(path, ":h")
  M.ensure_dir(dir)

  local fd = assert(uv.fs_open(path, "w", 420))
  assert(uv.fs_write(fd, content, 0))
  uv.fs_close(fd)
end

function M.chmod(path, mode)
  pcall(uv.fs_chmod, path, mode)
end

function M.read_json(path)
  local content = M.read_file(path)
  if not content or content == "" then
    return nil
  end
  return vim.json.decode(content, { luanil = { object = true, array = true } })
end

function M.write_json_atomic(path, value)
  local dir = vim.fn.fnamemodify(path, ":h")
  M.ensure_dir(dir)

  local tmp = string.format("%s.tmp.%d", path, uv.hrtime())
  local content = vim.json.encode(value)
  M.write_file(tmp, content)

  local ok = uv.fs_rename(tmp, path)
  if ok then
    return
  end

  pcall(uv.fs_unlink, path)
  assert(uv.fs_rename(tmp, path))
end

function M.exists(path)
  return vim.fn.filereadable(path) == 1 or vim.fn.isdirectory(path) == 1
end

function M.unlink(path)
  pcall(uv.fs_unlink, path)
end

return M

