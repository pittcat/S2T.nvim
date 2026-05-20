local M = {}

local function split_lines(text)
  if text == "" then
    return { "" }
  end
  return vim.split(text, "\n", { plain = true })
end

function M.insert_at_cursor(text)
  local bufnr = vim.api.nvim_get_current_buf()
  if not vim.api.nvim_get_option_value("modifiable", { buf = bufnr }) then
    return false
  end
  local lines = split_lines(text)
  vim.api.nvim_put(lines, "c", true, true)
  return true
end

function M.yank_to_register(reg, text)
  vim.fn.setreg(reg, text)
end

function M.get_visual_range()
  local mode = vim.fn.mode()
  if not mode:match("[vV\22]") then
    return nil
  end

  local bufnr = vim.api.nvim_get_current_buf()
  local start_pos = vim.fn.getpos("'<")
  local end_pos = vim.fn.getpos("'>")
  local start_row = start_pos[2] - 1
  local start_col = start_pos[3] - 1
  local end_row = end_pos[2] - 1
  local end_col = end_pos[3]

  if start_row > end_row or (start_row == end_row and start_col > end_col) then
    start_row, end_row = end_row, start_row
    start_col, end_col = end_col, start_col
  end

  return {
    bufnr = bufnr,
    start_row = start_row,
    start_col = start_col,
    end_row = end_row,
    end_col = end_col,
  }
end

function M.replace_visual_selection(text)
  local range = M.get_visual_range()
  if not range then
    return false
  end

  if not vim.api.nvim_get_option_value("modifiable", { buf = range.bufnr }) then
    return false
  end

  local lines = split_lines(text)
  vim.api.nvim_buf_set_text(range.bufnr, range.start_row, range.start_col, range.end_row, range.end_col, lines)
  return true
end

function M.get_current_line()
  return vim.api.nvim_get_current_line()
end

function M.get_selection_text()
  local range = M.get_visual_range()
  if not range then
    return nil
  end
  local lines = vim.api.nvim_buf_get_text(range.bufnr, range.start_row, range.start_col, range.end_row, range.end_col, {})
  return table.concat(lines, "\n")
end

return M

