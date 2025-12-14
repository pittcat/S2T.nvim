local Layout = require("nui.layout")
local Popup = require("nui.popup")

local M = {}

local function set_lines(bufnr, text, modifiable)
  vim.api.nvim_buf_set_option(bufnr, "modifiable", true)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, vim.split(text or "", "\n", { plain = true }))
  vim.api.nvim_buf_set_option(bufnr, "modifiable", modifiable and true or false)
end

function M.open(opts)
  opts = opts or {}

  local width = math.min(140, math.floor(vim.o.columns * 0.92))
  local height = math.min(38, math.floor(vim.o.lines * 0.85))

  local original_popup = Popup({
    border = { style = "rounded", text = { top = opts.original_title or " Original ", top_align = "center" } },
    win_options = { winblend = 5, wrap = true, linebreak = true, breakindent = true },
  })

  local result_popup = Popup({
    border = { style = "rounded", text = { top = opts.result_title or " Result ", top_align = "center" } },
    enter = opts.enter ~= nil and opts.enter or true,
    focusable = true,
    win_options = { winblend = 5, wrap = true, linebreak = true, breakindent = true },
  })

  local layout = Layout(
    { relative = "editor", position = "50%", size = { width = width, height = height } },
    Layout.Box({
      Layout.Box(original_popup, { size = "50%" }),
      Layout.Box(result_popup, { size = "50%" }),
    }, { dir = "row" })
  )

  layout:mount()

  vim.api.nvim_buf_set_option(original_popup.bufnr, "buftype", "nofile")
  vim.api.nvim_buf_set_option(original_popup.bufnr, "swapfile", false)
  vim.api.nvim_buf_set_option(original_popup.bufnr, "bufhidden", "wipe")
  vim.api.nvim_buf_set_option(original_popup.bufnr, "modifiable", false)

  vim.api.nvim_buf_set_option(result_popup.bufnr, "buftype", "nofile")
  vim.api.nvim_buf_set_option(result_popup.bufnr, "swapfile", false)
  vim.api.nvim_buf_set_option(result_popup.bufnr, "bufhidden", "wipe")
  vim.api.nvim_buf_set_option(result_popup.bufnr, "modifiable", true)

  set_lines(original_popup.bufnr, opts.original or "", false)
  set_lines(result_popup.bufnr, opts.result or "", true)

  local function close()
    if layout then
      layout:unmount()
    end
  end

  local function accept()
    local lines = vim.api.nvim_buf_get_lines(result_popup.bufnr, 0, -1, false)
    local text = table.concat(lines, "\n")
    close()
    if opts.on_accept then
      opts.on_accept(text)
    end
  end

  local function cancel()
    close()
    if opts.on_cancel then
      opts.on_cancel()
    end
  end

  vim.keymap.set("n", "q", cancel, { buffer = result_popup.bufnr, nowait = true, silent = true })
  vim.keymap.set({ "n", "i" }, "<Esc>", cancel, { buffer = result_popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "<CR>", accept, { buffer = result_popup.bufnr, nowait = true, silent = true })
  vim.keymap.set({ "n", "i" }, "<C-s>", accept, { buffer = result_popup.bufnr, nowait = true, silent = true })

  vim.keymap.set("n", "y", function()
    local lines = vim.api.nvim_buf_get_lines(result_popup.bufnr, 0, -1, false)
    vim.fn.setreg("+", table.concat(lines, "\n"))
    require("s2t.ui.notify").info("Copied to clipboard")
  end, { buffer = result_popup.bufnr, nowait = true, silent = true })

  vim.keymap.set("n", "?", function()
    vim.api.nvim_echo({ { "Enter/Ctrl-s: accept, y: copy, q/Esc: cancel", "Normal" } }, false, {})
  end, { buffer = result_popup.bufnr, nowait = true, silent = true })

  return {
    close = close,
    accept = accept,
    cancel = cancel,
  }
end

return M
