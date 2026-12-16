local M = {}

local function notify(msg, level)
  -- 检查配置是否启用 nvim/vim notify
  local cfg = require("s2t.config").get()
  local use_nvim_notify = not (cfg.ui and cfg.ui.notify == false)

  if use_nvim_notify then
    local ok, nvim_notify = pcall(require, "notify")
    if ok then
      nvim_notify(msg, level, { title = "S2T.nvim" })
      return
    end
  end

  -- ui.notify = false 只应关闭 nvim-notify 弹窗，不能把 WARN/ERROR 一起吞掉：
  -- 否则转写失败（如麦克风静音导致豆包返回 no valid speech）会完全静默，用户无从排查。
  if not use_nvim_notify and (level or vim.log.levels.INFO) < vim.log.levels.WARN then
    return
  end

  vim.notify(msg, level, { title = "S2T.nvim" })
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

