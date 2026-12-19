local defaults = require("s2t.config.defaults")
local schema = require("s2t.config.schema")
local fs = require("s2t.util.fs")
local log = require("s2t.util.log")

local M = {}

local state = {
  loaded = false,
  config = nil,
}

local function deep_merge(dst, src)
  if type(src) ~= "table" then
    return dst
  end
  for key, value in pairs(src) do
    if type(value) == "table" and type(dst[key]) == "table" then
      if vim.islist(value) and vim.islist(dst[key]) then
        -- Lists (e.g. output.tmux.hosts) are replaced wholesale, never
        -- index-merged. Empty map-shaped override sections (e.g. an empty
        -- env_overrides().doubao table) must not erase map defaults.
        dst[key] = vim.deepcopy(value)
      else
        deep_merge(dst[key], value)
      end
    else
      dst[key] = value
    end
  end
  return dst
end

local function load_file(path)
  local ok, data = pcall(fs.read_json, path)
  if ok then
    return data
  end
  return nil
end

local function map_credentials(data)
  if type(data) ~= "table" then
    return {}
  end

  local out = {}

  local doubao = data.doubao
  if type(doubao) == "table" then
    out.doubao = {
      api_key = doubao.api_key or doubao.apiKey or nil,
      app_key = doubao.app_key or doubao.appKey or doubao.appId or nil,
      access_key = doubao.access_key or doubao.accessKey or doubao.accessToken or nil,
      secret_key = doubao.secret_key or doubao.secretKey or nil,
    }
  end

  local deepseek = data.deepseek
  if type(deepseek) == "table" then
    out.deepseek = {
      api_key = deepseek.api_key or deepseek.apiKey or nil,
      model = deepseek.model or nil,
      base_url = deepseek.base_url or deepseek.baseUrl or nil,
    }
  end


  return out
end

local function env_overrides()
  return {
    doubao = {
      api_key = os.getenv("S2T_DOUBAO_API_KEY") or os.getenv("DOUBAO_API_KEY"),
      app_key = os.getenv("S2T_DOUBAO_APP_KEY") or os.getenv("DOUBAO_APP_KEY"),
      access_key = os.getenv("S2T_DOUBAO_ACCESS_KEY") or os.getenv("DOUBAO_ACCESS_KEY"),
      secret_key = os.getenv("S2T_DOUBAO_SECRET_KEY") or os.getenv("DOUBAO_SECRET_KEY"),
    },
    deepseek = {
      api_key = os.getenv("S2T_DEEPSEEK_API_KEY") or os.getenv("DEEPSEEK_API_KEY"),
      base_url = os.getenv("S2T_DEEPSEEK_BASE_URL") or os.getenv("DEEPSEEK_BASE_URL"),
      model = os.getenv("S2T_DEEPSEEK_MODEL") or os.getenv("DEEPSEEK_MODEL"),
      max_tokens = tonumber(os.getenv("S2T_DEEPSEEK_MAX_TOKENS") or os.getenv("DEEPSEEK_MAX_TOKENS") or ""),
      thinking = (function()
        local v = os.getenv("S2T_DEEPSEEK_THINKING") or os.getenv("DEEPSEEK_THINKING")
        if v == nil or v == "" then
          return nil
        end
        v = v:lower()
        if v == "0" or v == "false" or v == "no" or v == "off" then
          return false
        end
        return v == "1" or v == "true" or v == "yes" or v == "on"
      end)(),
    },
  }
end

local function normalize(cfg)
  if cfg.deepseek and cfg.deepseek.base_url then
    cfg.deepseek.base_url = cfg.deepseek.base_url:gsub("/+$", "")
  end
  return cfg
end

local function strip_secrets(cfg)
  local out = vim.deepcopy(cfg)
  if out.doubao then
    out.doubao.api_key = nil
    out.doubao.app_key = nil
    out.doubao.access_key = nil
    out.doubao.secret_key = nil
  end
  if out.deepseek then
    out.deepseek.api_key = nil
  end
  return out
end

local function load_if_needed()
  if state.loaded then
    return
  end

  local cfg = defaults.get()
  if vim.env.S2T_CONFIG_TEST_ISOLATED ~= "1" then
    local file_cfg = load_file(cfg.paths.config_file) or {}
    deep_merge(cfg, file_cfg)
    local creds_cfg = map_credentials(load_file(cfg.paths.credentials_file))
    deep_merge(cfg, creds_cfg)
    deep_merge(cfg, env_overrides())
  end

  state.config = normalize(cfg)
  state.loaded = true
end

function M.get()
  load_if_needed()
  return state.config
end

function M.setup(opts)
  load_if_needed()
  if opts then
    deep_merge(state.config, opts)
    state.config = normalize(state.config)
    local errors = schema.validate_config(state.config)
    if #errors > 0 then
      for _, err in ipairs(errors) do
        log.warn("Config", err)
      end
    end
  end
  return state.config
end

function M.save(partial)
  load_if_needed()
  if partial then
    deep_merge(state.config, partial)
  end

  local cfg = normalize(state.config)
  local to_write = strip_secrets(cfg)

  fs.ensure_dir(cfg.paths.base_dir)
  fs.write_json_atomic(cfg.paths.config_file, to_write)
  fs.chmod(cfg.paths.config_file, 384) -- 0600
  state.config = cfg
end

return M
