local Popup = require("nui.popup")
local event = require("nui.utils.autocmd").event

local uv = vim.uv or vim.loop

local M = {}

local function set_lines(bufnr, lines)
  vim.api.nvim_buf_set_option(bufnr, "modifiable", true)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.api.nvim_buf_set_option(bufnr, "modifiable", false)
end

function M.open(opts)
  opts = opts or {}

  local popup = Popup({
    relative = "editor",
    position = "50%",
    size = { width = 52, height = 8 },
    border = {
      style = "rounded",
      text = { top = " 🎙️  Recording ", top_align = "center" },
    },
    enter = true,
    focusable = true,
    win_options = { winblend = 10 },
  })

  popup:mount()
  vim.api.nvim_buf_set_option(popup.bufnr, "buftype", "nofile")
  vim.api.nvim_buf_set_option(popup.bufnr, "swapfile", false)
  vim.api.nvim_buf_set_option(popup.bufnr, "bufhidden", "wipe")
  vim.api.nvim_buf_set_option(popup.bufnr, "modifiable", false)

  local lines = {
    "",
    "  Status: Recording…",
    "  Duration: 0.0s",
    "  Size: 0 KB",
    "",
    "  Press q to transcribe | ESC to cancel",
    "",
  }
  set_lines(popup.bufnr, lines)

  local function stop_and_transcribe()
    if opts.on_stop then
      opts.on_stop()
    end
  end

  local function cancel_recording()
    if opts.on_cancel then
      opts.on_cancel()
    end
  end

  vim.keymap.set("n", "q", stop_and_transcribe, { buffer = popup.bufnr, nowait = true, silent = true })
  vim.keymap.set({ "n", "i" }, "<Esc>", cancel_recording, { buffer = popup.bufnr, nowait = true, silent = true })

  popup:on(event.BufLeave, function()
    -- keep recording running; just close UI
    popup:unmount()
  end)

  local function update(elapsed, path)
    lines[3] = string.format("  Duration: %.1fs", elapsed)
    local stat = path and uv.fs_stat(path) or nil
    local size_kb = stat and (stat.size / 1024.0) or 0
    lines[4] = string.format("  Size: %.1f KB", size_kb)
    set_lines(popup.bufnr, lines)
  end

  local function close()
    if popup and popup.winid and vim.api.nvim_win_is_valid(popup.winid) then
      popup:unmount()
    end
  end

  return {
    update = update,
    close = close,
  }
end

return M
