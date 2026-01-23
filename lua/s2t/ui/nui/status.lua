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

function M.open(opts)
  opts = opts or {}
  local title = opts.title or "S2T"

  local popup = Popup({
    relative = "editor",
    position = "50%",
    size = { width = 72, height = 10 },
    border = {
      style = "rounded",
      text = { top = " " .. title .. " ", top_align = "center" },
    },
    win_options = { winblend = 10 },
  })

  popup:mount()
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = popup.bufnr })
  vim.api.nvim_set_option_value("swapfile", false, { buf = popup.bufnr })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = popup.bufnr })
  vim.api.nvim_set_option_value("modifiable", false, { buf = popup.bufnr })

  local status = opts.status or "Working…"
  local body = opts.body or ""

  local function render()
    local lines = {
      "",
      "  Status: " .. status,
      "",
    }
    if body ~= "" then
      vim.list_extend(lines, vim.split(body, "\n", { plain = true }))
    end
    set_lines(popup.bufnr, lines)
  end

  render()

  local function set_status(msg)
    status = msg or ""
    render()
  end

  local function set_body(text)
    body = text or ""
    render()
  end

  local function close()
    if popup and popup.winid and vim.api.nvim_win_is_valid(popup.winid) then
      popup:unmount()
    end
  end

  return {
    set_status = set_status,
    set_body = set_body,
    close = close,
  }
end

return M
