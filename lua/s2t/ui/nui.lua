local M = {}

local function has_nui()
  return pcall(require, "nui.popup")
end

function M.config_wizard()
  require("s2t.ui.config").open()
end

return M
