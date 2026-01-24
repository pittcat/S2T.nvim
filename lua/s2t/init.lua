local log = require("s2t.util.log")

local M = {}

function M.bootstrap()
  require("s2t.config").get()
  require("s2t.commands").register()
  require("s2t.init").setup_autocmds()
end

function M.setup(opts)
  require("s2t.config").setup(opts)
  require("s2t.commands").register()
  require("s2t.init").setup_autocmds()
end

-- 设置自动命令
function M.setup_autocmds()
  local group = vim.api.nvim_create_augroup("S2T", { clear = true })
  
  -- 监听标签页切换，显示待确认的弹窗
  vim.api.nvim_create_autocmd("TabEnter", {
    group = group,
    pattern = "*",
    callback = function()
      local current_tabpage = vim.api.nvim_get_current_tabpage()
      
      -- 延迟执行，确保 tabpage 切换完成
      vim.schedule(function()
        local orchestrator = require("s2t.core.orchestrator")

        -- 仅在调试/追踪模式下记录日志
        log.debug("Init", "TabEnter", { tabpage = current_tabpage })
        
        -- 显示待确认的弹窗
        orchestrator.show_confirm_for_tabpage(current_tabpage)
      end)
    end,
  })
end

return M
