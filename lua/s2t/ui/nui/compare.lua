local Layout = require("nui.layout")
local Popup = require("nui.popup")
local event = require("nui.utils.autocmd").event

local M = {}

local function set_lines(bufnr, text, modifiable)
  vim.api.nvim_set_option_value("modifiable", true, { buf = bufnr })
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, vim.split(text or "", "\n", { plain = true }))
  vim.api.nvim_set_option_value("modifiable", modifiable and true or false, { buf = bufnr })
end

function M.open(opts)
  opts = opts or {}

  local width = math.min(140, math.floor(vim.o.columns * 0.92))
  local height = math.min(38, math.floor(vim.o.lines * 0.85))

  local result_border_text = {
    top = opts.result_title or " Result ",
    top_align = "center",
  }
  if opts.target_label or opts.status_label then
    local parts = {}
    if opts.status_label and opts.status_label ~= "" then
      table.insert(parts, opts.status_label)
    end
    if opts.target_label and opts.target_label ~= "" then
      table.insert(parts, opts.target_label)
    end
    result_border_text.bottom = " " .. table.concat(parts, " | ") .. " "
    result_border_text.bottom_align = "center"
  end

  local original_popup = Popup({
    border = { style = "rounded", text = { top = opts.original_title or " Original ", top_align = "center" } },
    win_options = { winblend = 5, wrap = true, linebreak = true, breakindent = true },
  })

  local result_popup = Popup({
    border = { style = "rounded", text = result_border_text },
    enter = opts.enter == true,  -- 正确处理 false 和 nil 的情况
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

  vim.api.nvim_set_option_value("buftype", "nofile", { buf = original_popup.bufnr })
  vim.api.nvim_set_option_value("swapfile", false, { buf = original_popup.bufnr })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = original_popup.bufnr })
  vim.api.nvim_set_option_value("modifiable", false, { buf = original_popup.bufnr })

  vim.api.nvim_set_option_value("buftype", "nofile", { buf = result_popup.bufnr })
  vim.api.nvim_set_option_value("swapfile", false, { buf = result_popup.bufnr })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = result_popup.bufnr })
  vim.api.nvim_set_option_value("modifiable", true, { buf = result_popup.bufnr })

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
    vim.schedule(function()
      if opts.on_accept then
        opts.on_accept(text)
      end
    end)
  end

  local function cancel()
    close()
    vim.schedule(function()
      if opts.on_cancel then
        opts.on_cancel()
      end
    end)
  end

  vim.keymap.set("n", "q", cancel, { buffer = result_popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "<Esc>", cancel, { buffer = result_popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "<CR>", accept, { buffer = result_popup.bufnr, nowait = true, silent = true })
  vim.keymap.set({ "n", "i" }, "<C-s>", accept, { buffer = result_popup.bufnr, nowait = true, silent = true })

  vim.keymap.set("n", "y", function()
    local lines = vim.api.nvim_buf_get_lines(result_popup.bufnr, 0, -1, false)
    vim.fn.setreg("+", table.concat(lines, "\n"))
    require("s2t.ui.notify").info("Copied to clipboard")
  end, { buffer = result_popup.bufnr, nowait = true, silent = true })

  vim.keymap.set("n", "?", function()
    vim.api.nvim_echo({ { "Enter/Ctrl-s: accept, y: copy, q: cancel", "Normal" } }, false, {})
  end, { buffer = result_popup.bufnr, nowait = true, silent = true })

  -- Record the tabpage where popup is located, to determine if it's a cross-tab switch
  local popup_tabpage = vim.api.nvim_win_get_tabpage(result_popup.winid)

  result_popup:on(event.BufLeave, function()
    -- Delay execution to ensure tabpage switch is complete
    vim.schedule(function()
      -- Check if popup is still valid
      if not result_popup.winid or not vim.api.nvim_win_is_valid(result_popup.winid) then
        return
      end
      -- Only close popup when switching buffers within the same tabpage
      -- If cross-tabpage switch, keep popup (user might switch back)
      local current_tabpage = vim.api.nvim_get_current_tabpage()
      if current_tabpage == popup_tabpage then
        layout:unmount()
      end
    end)
  end)

  return {
    close = close,
    accept = accept,
    cancel = cancel,
    winid = result_popup.winid,  -- 返回窗口 ID，用于焦点管理
  }
end

return M
