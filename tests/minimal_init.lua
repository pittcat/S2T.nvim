vim.opt.loadplugins = false
vim.opt.swapfile = false
vim.opt.shadafile = "NONE"
vim.opt.runtimepath:prepend(vim.fn.getcwd())
for _, key in ipairs({ "TMUX", "TMUX_PANE", "CMUX_TUI_TERMINAL_ID", "CMUX_SURFACE_ID", "CMUX_WORKSPACE_ID", "CMUX_TAB_ID", "CMUX_SOCKET_PATH" }) do
  vim.env[key] = nil
end
