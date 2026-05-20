local Popup = require("nui.popup")
local event = require("nui.utils.autocmd").event

local notify = require("s2t.ui.notify")

local M = {}

local function get_buf_text(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  return table.concat(lines, "\n")
end

local function set_buf_text(bufnr, text)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, vim.split(text or "", "\n", { plain = true }))
end

function M.open(opts)
  opts = opts or {}

  local title = opts.title or " Result "
  local initial = opts.text or ""

  local width = math.min(120, math.floor(vim.o.columns * 0.9))
  local height = math.min(30, math.floor(vim.o.lines * 0.8))

  local popup = Popup({
    relative = "editor",
    position = "50%",
    size = { width = width, height = height },
    border = {
      style = "rounded",
      text = { top = " " .. title .. " ", top_align = "center" },
    },
    enter = opts.enter == true,
    focusable = true,
    win_options = { winblend = 5, wrap = true, linebreak = true, breakindent = true },
  })

  popup:mount()

  vim.api.nvim_set_option_value("buftype", "nofile", { buf = popup.bufnr })
  vim.api.nvim_set_option_value("swapfile", false, { buf = popup.bufnr })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = popup.bufnr })
  vim.api.nvim_set_option_value("modifiable", true, { buf = popup.bufnr })

  set_buf_text(popup.bufnr, initial)

  local function close()
    if popup and popup.winid and vim.api.nvim_win_is_valid(popup.winid) then
      popup:unmount()
    end
  end

  local function accept()
    local text = get_buf_text(popup.bufnr)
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

  local function copy()
    vim.fn.setreg("+", get_buf_text(popup.bufnr))
    notify.info("Copied to clipboard")
  end

  local function polish()
    local text = get_buf_text(popup.bufnr)
    close()
    vim.schedule(function()
      if opts.on_polish then
        opts.on_polish(text)
      end
    end)
  end

  vim.keymap.set("n", "q", cancel, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "<Esc>", cancel, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "<CR>", accept, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set({ "n", "i" }, "<C-s>", accept, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "y", copy, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set("n", "p", polish, { buffer = popup.bufnr, nowait = true, silent = true })

  vim.keymap.set("n", "?", function()
    vim.api.nvim_echo({ { "Enter/Ctrl-s: paste, y: copy, p: polish, q: cancel", "Normal" } }, false, {})
  end, { buffer = popup.bufnr, nowait = true, silent = true })

  -- Record the tabpage where popup is located, to determine if it's a cross-tab switch
  local popup_tabpage = vim.api.nvim_win_get_tabpage(popup.winid)

  popup:on(event.BufLeave, function()
    -- Delay execution to ensure tabpage switch is complete
    vim.schedule(function()
      -- Check if popup is still valid
      if not popup.winid or not vim.api.nvim_win_is_valid(popup.winid) then
        return
      end
      -- Only close popup when switching buffers within the same tabpage
      -- If cross-tabpage switch, keep popup (user might switch back)
      local current_tabpage = vim.api.nvim_get_current_tabpage()
      if current_tabpage == popup_tabpage then
        popup:unmount()
      end
    end)
  end)

  return {
    close = close,
    accept = accept,
    cancel = cancel,
    winid = popup.winid,  -- 返回窗口 ID，用于焦点管理
  }
end

return M
