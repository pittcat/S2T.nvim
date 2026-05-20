local Popup = require("nui.popup")

local M = {}

local function set_lines(bufnr, text)
  local lines = vim.split(text or "", "\n", { plain = true })
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
end

function M.edit_text(opts)
  opts = opts or {}
  local title = opts.title or "Edit"
  local initial = opts.initial or ""
  local on_save = opts.on_save
  local on_cancel = opts.on_cancel

  local width = math.min(100, math.floor(vim.o.columns * 0.8))
  local height = math.min(24, math.floor(vim.o.lines * 0.7))

  local popup = Popup({
    relative = "editor",
    position = "50%",
    size = { width = width, height = height },
    border = {
      style = "rounded",
      text = { top = " " .. title .. " ", top_align = "center" },
    },
    enter = true,
    focusable = true,
    win_options = { winblend = 10 },
  })

  popup:mount()
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = popup.bufnr })
  vim.api.nvim_set_option_value("swapfile", false, { buf = popup.bufnr })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = popup.bufnr })

  set_lines(popup.bufnr, initial)

  local function close()
    if popup and popup.winid and vim.api.nvim_win_is_valid(popup.winid) then
      popup:unmount()
    end
  end

  vim.keymap.set("n", "q", function()
    close()
    vim.schedule(function()
      if on_cancel then
        on_cancel()
      end
    end)
  end, { buffer = popup.bufnr, nowait = true, silent = true })

  vim.keymap.set("n", "<Esc>", function()
    close()
    vim.schedule(function()
      if on_cancel then
        on_cancel()
      end
    end)
  end, { buffer = popup.bufnr, nowait = true, silent = true })

  vim.keymap.set({ "n", "i" }, "<C-s>", function()
    local lines = vim.api.nvim_buf_get_lines(popup.bufnr, 0, -1, false)
    local text = table.concat(lines, "\n")
    close()
    vim.schedule(function()
      if on_save then
        on_save(text)
      end
    end)
  end, { buffer = popup.bufnr, nowait = true, silent = true })

  vim.keymap.set("n", "?", function()
    vim.api.nvim_echo({
      { "Ctrl-s: save, q/Esc: cancel", "Normal" },
    }, false, {})
  end, { buffer = popup.bufnr, nowait = true, silent = true })
end

return M
