local Popup = require("nui.popup")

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

-- 增量更新：只更新指定行
local function update_line(bufnr, line_num, text)
  -- 防御性检查: 确保 bufnr 是有效的数字类型且缓冲区存在
  if type(bufnr) ~= "number" or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  vim.api.nvim_set_option_value("modifiable", true, { buf = bufnr })
  vim.api.nvim_buf_set_lines(bufnr, line_num, line_num + 1, false, { text })
  vim.api.nvim_set_option_value("modifiable", false, { buf = bufnr })
  return true
end

function M.open()
  local popup = Popup({
    relative = "editor",
    position = "50%",
    size = { width = 72, height = 14 },
    border = {
      style = "rounded",
      text = { top = " ✨ Transcribing ", top_align = "center" },
    },
    win_options = { winblend = 10 },
  })

  popup:mount()
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = popup.bufnr })
  vim.api.nvim_set_option_value("swapfile", false, { buf = popup.bufnr })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = popup.bufnr })
  vim.api.nvim_set_option_value("modifiable", false, { buf = popup.bufnr })

  local status = "Waiting…"
  local last_partial = ""
  local last_header = "  Partial:"

  local function render(header)
    local body = {}
    if last_partial and last_partial ~= "" then
      body = vim.split(last_partial, "\n", { plain = true })
    end
    local lines = {
      "",
      string.format("  Status: %s", status),
      "",
      header or "  Partial:",
      "",
    }
    vim.list_extend(lines, body)
    set_lines(popup.bufnr, lines)
    last_header = header or "  Partial:"
  end

  render()

  local function set_status(msg)
    status = msg
    -- 增量更新：仅更新状态行（第 2 行，索引为 1）
    update_line(popup.bufnr, 1, string.format("  Status: %s", status))
  end

  local function update_partial(text)
    if last_partial == text then
      return
    end
    last_partial = text or ""
    -- 部分文本变化时需要全量更新
    render("  Partial:")
  end

  local function update_final(text)
    last_partial = text or ""
    status = "Done"
    render("  ✓ Final:")
    vim.defer_fn(function()
      if popup and popup.winid and vim.api.nvim_win_is_valid(popup.winid) then
        popup:unmount()
      end
    end, 1500)
  end

  local function close()
    if popup and popup.winid and vim.api.nvim_win_is_valid(popup.winid) then
      popup:unmount()
    end
  end

  return {
    set_status = set_status,
    update_partial = update_partial,
    update_final = update_final,
    close = close,
  }
end

return M
