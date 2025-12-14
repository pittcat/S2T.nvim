local M = {}

function M.bootstrap()
  require("s2t.config").get()
  require("s2t.commands").register()
end

function M.setup(opts)
  require("s2t.config").setup(opts)
  require("s2t.commands").register()
end

return M

