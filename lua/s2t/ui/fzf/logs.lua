local fzf = require("fzf-lua")

local fs = require("s2t.util.fs")
local notify = require("s2t.ui.notify")

local M = {}

local function tail_lines(text, max_lines)
  local lines = vim.split(text or "", "\n", { plain = true })
  if #lines <= max_lines then
    return lines
  end
  local start = #lines - max_lines + 1
  return vim.list_slice(lines, start, #lines)
end

local function open_scratch(lines)
  vim.cmd("tabnew")
  local bufnr = vim.api.nvim_get_current_buf()
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = bufnr })
  vim.api.nvim_set_option_value("swapfile", false, { buf = bufnr })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = bufnr })
  vim.api.nvim_buf_set_name(bufnr, "S2T Logs")
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.api.nvim_set_option_value("modifiable", false, { buf = bufnr })
end

function M.show()
  local cfg = require("s2t.config").get()
  local log_path = cfg.paths and cfg.paths.log_file
  if not log_path or not fs.exists(log_path) then
    notify.warn("No log file yet")
    return
  end

  local content = fs.read_file(log_path) or ""
  local lines = tail_lines(content, 1000)

  fzf.fzf_exec(lines, {
    prompt = "S2T Logs> ",
    preview = function(selected)
      local line = selected[1] or ""
      local ok, obj = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
      if ok and type(obj) == "table" then
        return vim.inspect(obj)
      end
      return line
    end,
    actions = {
      ["default"] = function()
        open_scratch(lines)
      end,
    },
  })
end

return M

