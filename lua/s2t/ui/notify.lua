local M = {}

local function notify(msg, level)
  local ok, nvim_notify = pcall(require, "notify")
  if ok then
    nvim_notify(msg, level, { title = "S2T.nvim" })
  else
    vim.notify(msg, level, { title = "S2T.nvim" })
  end
end

function M.info(msg)
  notify(msg, vim.log.levels.INFO)
end

function M.warn(msg)
  notify(msg, vim.log.levels.WARN)
end

function M.error(msg)
  notify(msg, vim.log.levels.ERROR)
end

return M

