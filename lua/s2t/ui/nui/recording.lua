local Popup = require("nui.popup")
local event = require("nui.utils.autocmd").event

local uv = vim.uv or vim.loop

local M = {}

local function set_lines(bufnr, lines)
  -- 防御性检查: 确保 bufnr 是有效的数字类型且缓冲区存在
  if type(bufnr) ~= "number" or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  vim.api.nvim_set_option_value("modifiable", true, { buf = bufnr })
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.api.nvim_set_option_value("modifiable", false, { buf = bufnr })
  return true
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
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = popup.bufnr })
  vim.api.nvim_set_option_value("swapfile", false, { buf = popup.bufnr })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = popup.bufnr })
  vim.api.nvim_set_option_value("modifiable", false, { buf = popup.bufnr })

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
        -- 弹窗没了但录音仍在后台继续：提示用户如何停止，避免 sox 孤儿化
        vim.notify(
          "S2T: recording continues — press <leader>sr to stop & transcribe, :S2TCancel to abort",
          vim.log.levels.INFO
        )
      end
    end)
  end)

  local function update(elapsed, path)
    -- Check popup existence first (nui popup may be unmounted but object still exists)
    if not popup or not popup.winid or not popup.bufnr or type(popup.bufnr) ~= "number" then
      return
    end
    if not vim.api.nvim_win_is_valid(popup.winid) then
      return
    end
    local bufnr = popup.bufnr
    if not vim.api.nvim_buf_is_valid(bufnr) then
      return
    end
    lines[3] = string.format("  Duration: %.1fs", elapsed)
    local stat = path and uv.fs_stat(path) or nil
    local size_kb = stat and (stat.size / 1024.0) or 0
    lines[4] = string.format("  Size: %.1f KB", size_kb)
    set_lines(bufnr, lines)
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
