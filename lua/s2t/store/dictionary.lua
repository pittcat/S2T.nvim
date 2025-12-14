local fs = require("s2t.util.fs")

local M = {}

local function read_all(cfg)
  local data = fs.read_json(cfg.paths.dictionary_file)
  if type(data) == "table" and type(data.mappings) == "table" then
    return data.mappings
  end
  if type(data) == "table" then
    return data
  end
  return {}
end

local function write_all(cfg, mappings)
  fs.write_json_atomic(cfg.paths.dictionary_file, { version = 1, mappings = mappings })
end

function M.get_mappings()
  local cfg = require("s2t.config").get()
  return read_all(cfg)
end

function M.list()
  local mappings = M.get_mappings()
  local items = {}
  for wrong, correct in pairs(mappings) do
    table.insert(items, { wrong = wrong, correct = correct })
  end
  table.sort(items, function(a, b)
    return a.wrong < b.wrong
  end)
  return items
end

function M.upsert(wrong, correct)
  local cfg = require("s2t.config").get()
  local mappings = read_all(cfg)
  mappings[wrong] = correct
  write_all(cfg, mappings)
end

function M.delete(wrong)
  local cfg = require("s2t.config").get()
  local mappings = read_all(cfg)
  mappings[wrong] = nil
  write_all(cfg, mappings)
end

return M

