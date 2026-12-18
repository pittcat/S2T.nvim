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
  local vpos = vim.fn.getpos("v")
  local cpos = vim.fn.getpos(".")
  if vpos[2] == 0 or cpos[2] == 0 then
    return nil
  end

  local modechar = mode:sub(1, 1)
  local vrow, vcol = vpos[2] - 1, vpos[3] - 1
  local crow, ccol = cpos[2] - 1, cpos[3] - 1

  if modechar == "V" then
    local start_row = math.min(vrow, crow)
    local end_row = math.max(vrow, crow)
    local last_line = vim.api.nvim_buf_get_lines(bufnr, end_row, end_row + 1, false)[1] or ""
    return {
      bufnr = bufnr,
      start_row = start_row,
      start_col = 0,
      end_row = end_row,
      end_col = #last_line,
    }
  end

  -- Characterwise / blockwise: use the live visual anchor and cursor so
  -- selection polish works without requiring stale '< '> marks.
  if vrow > crow or (vrow == crow and vcol > ccol) then
    vrow, crow = crow, vrow
    vcol, ccol = ccol, vcol
  end
  local end_line = vim.api.nvim_buf_get_lines(bufnr, crow, crow + 1, false)[1] or ""
  local end_col = math.min(ccol + 1, #end_line)
  return {
    bufnr = bufnr,
    start_row = vrow,
    start_col = vcol,
    end_row = crow,
    end_col = end_col,
  }
end

function M.replace_visual_selection(text, explicit_range)
  local range = explicit_range or M.get_visual_range()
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

function M.get_selection_text(explicit_range)
  local range = explicit_range or M.get_visual_range()
  if not range then
    return nil
  end
  local lines = vim.api.nvim_buf_get_text(range.bufnr, range.start_row, range.start_col, range.end_row, range.end_col, {})
  return table.concat(lines, "\n")
end

return M

