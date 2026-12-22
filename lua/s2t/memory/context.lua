-- Adapter-side caller context for s2t-memory P0/P1 experience switches.
-- Owns three pieces of caller-supplied context (the CLI never scans files):
--   1. project registry: opaque project_id per trusted project root (persisted)
--   2. document terms:   terms extracted from the current buffer (<= 32)
--   3. session terms:    in-memory source->target table (<= 64, 1800s TTL)
local fs = require("s2t.util.fs")
local log = require("s2t.util.log")

local M = {}

local SESSION_TTL_SECONDS = 1800
local SESSION_MAX_TERMS = 64
local DOCUMENT_MAX_TERMS = 32
local DOCUMENT_MAX_BYTES = 256 * 1024

-- ---------------------------------------------------------------------------
-- project registry
-- ---------------------------------------------------------------------------

local registry_cache = nil

local function registry_path()
  local ok, config = pcall(require, "s2t.config")
  if not ok or type(config.get) ~= "function" then
    return nil
  end
  local cfg = config.get()
  local base = type(cfg.paths) == "table" and cfg.paths.base_dir or nil
  if type(base) ~= "string" or base == "" then
    return nil
  end
  return fs.join(base, "memory-projects.json")
end

local function read_registry_file(path)
  local fd = io.open(path, "r")
  if not fd then
    return nil
  end
  local data = fd:read("*a")
  fd:close()
  local ok, decoded = pcall(vim.json.decode, data)
  if not ok or type(decoded) ~= "table" then
    return nil
  end
  return decoded
end

local function load_registry()
  if registry_cache then
    return registry_cache
  end
  registry_cache = { projects = {} }
  local path = registry_path()
  if not path then
    return registry_cache
  end
  local data = read_registry_file(path)
  if type(data) == "table" and type(data.projects) == "table" then
    for root, entry in pairs(data.projects) do
      if type(root) == "string" and type(entry) == "table"
        and type(entry.id) == "string" and entry.id ~= "" then
        registry_cache.projects[root] = { id = entry.id }
      end
    end
  end
  return registry_cache
end

local function save_registry(registry)
  registry_cache = registry
  local path = registry_path()
  if not path then
    return
  end
  local dir = vim.fn.fnamemodify(path, ":h")
  pcall(vim.fn.mkdir, dir, "p")
  local tmp = path .. ".tmp." .. tostring(vim.fn.getpid())
  local fd = io.open(tmp, "w")
  if not fd then
    log.warn("Memory", "project registry save failed", { path = path })
    return
  end
  fd:write(vim.json.encode(registry))
  fd:close()
  local uv = vim.uv or vim.loop
  pcall(uv.fs_chmod, tmp, 384) -- 0600
  os.rename(tmp, path)
end

local function is_git_root(dir)
  local marker = fs.join(dir, ".git")
  return vim.fn.isdirectory(marker) == 1 or vim.fn.filereadable(marker) == 1
end

---Find the trusted project root for a directory by walking up to the
---nearest `.git` marker. Falls back to the directory itself.
---@param dir string|nil
---@return string|nil
function M.find_root(dir)
  if type(dir) ~= "string" or dir == "" then
    return nil
  end
  dir = vim.fn.fnamemodify(dir, ":p"):gsub("/$", "")
  local current = dir
  while true do
    if is_git_root(current) then
      return current
    end
    local parent = vim.fn.fnamemodify(current, ":h")
    if parent == current or parent == "" or parent == "/" then
      break
    end
    current = parent
  end
  return dir
end

---Resolve (or lazily create) the opaque project_id for a directory.
---Returns nil when no directory can be determined.
---@param dir string|nil
---@return table|nil { id: string, root: string }
function M.project_for_dir(dir)
  local root = M.find_root(dir)
  if not root then
    return nil
  end
  local registry = load_registry()
  local entry = registry.projects[root]
  if entry then
    return { id = entry.id, root = root }
  end
  local uuid = require("s2t.util.uuid")
  entry = { id = "prj-" .. uuid.v4():gsub("-", ""):sub(1, 16) }
  registry.projects[root] = entry
  save_registry(registry)
  return { id = entry.id, root = root }
end

---Read-only project lookup: resolves the root like project_for_dir but
---never creates or persists a registry entry.
---@param dir string|nil
---@return table|nil { id: string, root: string }
function M.lookup_project_for_dir(dir)
  local root = M.find_root(dir)
  if not root then
    return nil
  end
  local registry = load_registry()
  local entry = registry.projects[root]
  if entry then
    return { id = entry.id, root = root }
  end
  return nil
end

---Resolve the project for an origin captured at recording time.
---@param origin table|nil
---@return table|nil
function M.project_for_origin(origin)
  local dir = nil
  if origin and origin.winid and vim.api.nvim_win_is_valid(origin.winid) then
    local ok, cwd = pcall(vim.fn.getcwd, origin.winid)
    if ok and type(cwd) == "string" and cwd ~= "" then
      dir = cwd
    end
  end
  if not dir then
    dir = vim.fn.getcwd()
  end
  return M.project_for_dir(dir)
end

-- ---------------------------------------------------------------------------
-- document terms
-- ---------------------------------------------------------------------------

local function is_ascii(text)
  return text:find("[\128-\255]") == nil
end

local function push_document_item(items, seen, target, alias)
  if type(target) ~= "string" then
    return
  end
  target = vim.trim(target)
  if target == "" or #target > 256 then
    return
  end
  local key = target:lower()
  if seen[key] then
    return
  end
  if #items >= DOCUMENT_MAX_TERMS then
    return
  end
  seen[key] = true
  local item = { target = target }
  if type(alias) == "string" then
    alias = vim.trim(alias)
    if alias ~= "" and alias:lower() ~= key and #alias <= 256 then
      item.alias = alias
    end
  end
  table.insert(items, item)
end

---Extract read-only document terms ({target, alias?}, at most 32) from a
---buffer: paired forms like `中文（Term）`/`Term（中文）` become alias->target
---pairs (the ASCII side is the target), and frequent Latin/technical tokens
---become targets. Never persists content; used only as caller context.
---@param bufnr number|nil
---@return table[]
function M.document_terms(bufnr)
  local items = {}
  local seen = {}
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return items
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local counts = {}
  local total = 0
  for _, line in ipairs(lines) do
    if total < DOCUMENT_MAX_BYTES then
      total = total + #line
      -- Paired alias forms on one line: `A（B）` or `A(B)`. Character classes
      -- are ASCII-only (Lua classes are bytewise); fullwidth parens are
      -- matched as literal 3-byte sequences to keep byte offsets intact.
      for a, b in line:gmatch("([^%s()]+)（([^%s()]+)）") do
        if is_ascii(a) and not is_ascii(b) then
          push_document_item(items, seen, a, b)
        elseif is_ascii(b) and not is_ascii(a) then
          push_document_item(items, seen, b, a)
        else
          push_document_item(items, seen, a, nil)
          push_document_item(items, seen, b, nil)
        end
      end
      for a, b in line:gmatch("([^%s()]+)%(([^%s()]+)%)") do
        if is_ascii(a) and not is_ascii(b) then
          push_document_item(items, seen, a, b)
        elseif is_ascii(b) and not is_ascii(a) then
          push_document_item(items, seen, b, a)
        else
          push_document_item(items, seen, a, nil)
          push_document_item(items, seen, b, nil)
        end
      end
      -- Frequent Latin/technical tokens.
      for token in line:gmatch("[%a][%w%._%-]*[%w]") do
        if #token >= 2 and #token <= 64 then
          local key = token:lower()
          counts[key] = (counts[key] or 0) + 1
        end
      end
    end
  end
  local ranked = {}
  for key, count in pairs(counts) do
    if count >= 2 then
      table.insert(ranked, { key = key, count = count })
    end
  end
  table.sort(ranked, function(x, y)
    if x.count ~= y.count then
      return x.count > y.count
    end
    return x.key < y.key
  end)
  for _, entry in ipairs(ranked) do
    if #items >= DOCUMENT_MAX_TERMS then
      break
    end
    -- Recover the surface form from a case-insensitive position lookup.
    local surface = entry.key
    for _, line in ipairs(lines) do
      local found = line:lower():find(entry.key, 1, true)
      if found then
        surface = line:match("[%a][%w%._%-]*[%w]", found) or surface
        break
      end
    end
    push_document_item(items, seen, surface, nil)
  end
  return items
end

-- ---------------------------------------------------------------------------
-- session terms (in-memory, per project)
-- ---------------------------------------------------------------------------

local session_key = nil
local session_terms = {}
local session_order = {}

---Record (or refresh) a session-scoped source->target pair. Entries expire
---after 1800s of idle time and the table is an LRU capped at 64 entries.
---Switching projects clears the table.
---@param project_id string|nil
---@param source string
---@param target string
function M.add_session_term(project_id, source, target)
  if type(source) ~= "string" or source == "" or type(target) ~= "string" or target == ""
    or source == target then
    return
  end
  if #source > 256 or #target > 256 then
    return
  end
  if project_id ~= session_key then
    session_key = project_id
    session_terms = {}
    session_order = {}
  end
  local now = os.time()
  local key = source
  if session_terms[key] then
    for i, existing in ipairs(session_order) do
      if existing == key then
        table.remove(session_order, i)
        break
      end
    end
  end
  session_terms[key] = { source = source, target = target, updated_at = now }
  table.insert(session_order, key)
  while #session_order > SESSION_MAX_TERMS do
    local oldest = table.remove(session_order, 1)
    session_terms[oldest] = nil
  end
end

---Return session terms as caller context ({source, target, age_seconds},
---entries aged >= 1800s are omitted). Also prunes expired entries.
---@return table[]
function M.session_terms()
  local now = os.time()
  local out = {}
  for i = #session_order, 1, -1 do
    local key = session_order[i]
    local entry = session_terms[key]
    if entry then
      local age = now - entry.updated_at
      if age >= SESSION_TTL_SECONDS then
        session_terms[key] = nil
        table.remove(session_order, i)
      else
        table.insert(out, { source = entry.source, target = entry.target, age_seconds = age })
      end
    end
  end
  return out
end

function M.clear_session_terms()
  session_key = nil
  session_terms = {}
  session_order = {}
end

-- ---------------------------------------------------------------------------
-- cached project revisions (from correct responses)
-- ---------------------------------------------------------------------------

local project_revisions = {}

-- Whether the CLI project store knows this project id. Adapter-local ids are
-- withheld from correct/learn requests until the CLI confirms the project
-- (e.g. a response with project_revision); an unknown project id makes the
-- real CLI reject the whole request with not_found.
local project_cli_registration = {}

function M.set_project_cli_registered(project_id, registered)
  if type(project_id) ~= "string" or project_id == "" then
    return
  end
  project_cli_registration[project_id] = registered == true
end

function M.project_cli_registered(project_id)
  if type(project_id) ~= "string" then
    return false
  end
  return project_cli_registration[project_id] == true
end

function M.set_project_revision(project_id, revision)
  if type(project_id) ~= "string" or project_id == "" then
    return
  end
  if type(revision) ~= "number" or revision < 0 or revision ~= math.floor(revision) then
    return
  end
  project_revisions[project_id] = revision
  project_cli_registration[project_id] = true
end

function M.project_revision(project_id)
  if type(project_id) ~= "string" then
    return nil
  end
  return project_revisions[project_id]
end

function M.invalidate_project_revision(project_id)
  if type(project_id) == "string" then
    project_revisions[project_id] = nil
  end
end

---Test hook: drop all in-memory state (registry cache, session terms,
---revision cache).
function M._reset()
  registry_cache = nil
  session_key = nil
  session_terms = {}
  session_order = {}
  project_revisions = {}
  project_cli_registration = {}
end

return M
