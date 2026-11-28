local fs = require("s2t.util.fs")
local uuid = require("s2t.util.uuid")

local M = {}

local function title_from_text(text)
  local cleaned = (text or ""):gsub("\n", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  -- 按字符数截断而非字节数，避免把多字节 UTF-8 字符拦腰截断产生非法字节序列
  if vim.fn.strchars(cleaned) <= 50 then
    return cleaned
  end
  return vim.fn.strcharpart(cleaned, 0, 47) .. "..."
end

local function read_all(cfg)
  local data = fs.read_json(cfg.paths.history_file)
  if type(data) == "table" and type(data.items) == "table" then
    return data.items
  end
  if type(data) == "table" then
    return data
  end
  return {}
end

local function write_all(cfg, items)
  local payload = { version = 1, items = items }
  fs.write_json_atomic(cfg.paths.history_file, payload)
end

function M.list()
  local cfg = require("s2t.config").get()
  local items = read_all(cfg)
  table.sort(items, function(a, b)
    return (a.timestamp or 0) > (b.timestamp or 0)
  end)
  return items
end

function M.get(id)
  if not id then
    return nil
  end
  for _, item in ipairs(M.list()) do
    if item.id == id then
      return item
    end
  end
  return nil
end

function M.add(item)
  local cfg = require("s2t.config").get()
  fs.ensure_dir(cfg.paths.base_dir)

  local items = read_all(cfg)
  local now = os.time()
  local new_item = vim.tbl_deep_extend("force", {}, item or {})
  new_item.id = new_item.id or uuid.v4()
  new_item.timestamp = new_item.timestamp or now
  new_item.title = new_item.title or title_from_text(new_item.text or "")

  table.insert(items, 1, new_item)

  local max_items = (cfg.history and cfg.history.max_items) or 500
  while #items > max_items do
    table.remove(items, #items)
  end

  write_all(cfg, items)
  return new_item
end

function M.delete(id)
  local cfg = require("s2t.config").get()
  local items = read_all(cfg)
  for i, item in ipairs(items) do
    if item.id == id then
      table.remove(items, i)
      write_all(cfg, items)
      return item
    end
  end
  return nil
end

return M

