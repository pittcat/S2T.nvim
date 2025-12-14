local Popup = require("nui.popup")

local M = {}

local function set_lines(bufnr, lines)
  vim.api.nvim_buf_set_option(bufnr, "modifiable", true)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.api.nvim_buf_set_option(bufnr, "modifiable", false)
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
  vim.api.nvim_buf_set_option(popup.bufnr, "buftype", "nofile")
  vim.api.nvim_buf_set_option(popup.bufnr, "swapfile", false)
  vim.api.nvim_buf_set_option(popup.bufnr, "bufhidden", "wipe")
  vim.api.nvim_buf_set_option(popup.bufnr, "modifiable", false)

  local status = "Waiting…"
  local last_partial = ""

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
  end

  render()

  local function set_status(msg)
    status = msg
    render()
  end

  local function update_partial(text)
    last_partial = text or ""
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
