local fs = require("s2t.util.fs")
local log = require("s2t.util.log")
local notify = require("s2t.ui.notify")

local M = {}

local TEMPLATE = [[{
  "doubao": {
    "appKey": "YOUR_DOUBAO_APP_KEY",
    "accessToken": "YOUR_DOUBAO_ACCESS_TOKEN",
    "secretKey": "YOUR_DOUBAO_SECRET_KEY"
  },
  "deepseek": {
    "apiKey": "YOUR_DEEPSEEK_API_KEY",
    "model": "deepseek-chat",
    "baseUrl": "https://api.deepseek.com/v1"
  },
  "minimax": {
    "apiKey": "YOUR_MINIMAX_API_KEY",
    "model": "MiniMax-M2",
    "baseUrl": "https://api.minimaxi.com/anthropic"
  }
}
]]

function M.open()
  local cfg = require("s2t.config").get()
  local path = cfg.paths and cfg.paths.credentials_file
  if not path then
    notify.error("Missing credentials_file path")
    return
  end

  log.trace("ConfigUI", "open credentials file", { path = path })

  fs.ensure_dir(vim.fn.fnamemodify(path, ":h"))

  local existing = fs.read_file(path) or ""
  if existing:gsub("%s+", "") == "" then
    fs.write_file(path, TEMPLATE)
    fs.chmod(path, 384) -- 0600
    log.info("ConfigUI", "created credentials template", { path = path })
  end

  vim.cmd("edit " .. vim.fn.fnameescape(path))
  notify.info("Edit credentials.json (do not commit secrets)")
end

return M
