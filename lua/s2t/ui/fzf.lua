local M = {}

local function has_fzf()
  return pcall(require, "fzf-lua")
end

function M.show_history()
  if not has_fzf() then
    require("s2t.ui.notify").error("fzf-lua not installed")
    return
  end
  require("s2t.ui.fzf.history").show()
end

function M.manage_dictionary()
  if not has_fzf() then
    require("s2t.ui.notify").error("fzf-lua not installed")
    return
  end
  require("s2t.ui.fzf.dictionary").show()
end

function M.view_logs()
  if not has_fzf() then
    require("s2t.ui.notify").error("fzf-lua not installed")
    return
  end
  require("s2t.ui.fzf.logs").show()
end

return M
