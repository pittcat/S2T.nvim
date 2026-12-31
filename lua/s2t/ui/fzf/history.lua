local fzf = require("fzf-lua")

local history = require("s2t.store.history")
local buffer = require("s2t.util.buffer")
local fs = require("s2t.util.fs")
local log = require("s2t.util.log")
local notify = require("s2t.ui.notify")
local polish_diagnostics = require("s2t.core.polish_diagnostics")

local M = {}

local function parse_id(line)
  if not line then
    return nil
  end
  return line:match("^(.-)\t")
end

local function get_item_from_line(line)
  local id = parse_id(line)
  if not id then
    return nil
  end
  return history.get(id)
end

local function format_line(item)
  local ts = item.timestamp and os.date("%Y-%m-%d %H:%M", item.timestamp) or "unknown"
  local task = item.task_type or "raw"
  local title = item.title or ""
  local provider = item.provider or ""
  local duration = item.duration and string.format("%.1fs", item.duration) or nil
  local meta = duration and string.format("%s, %s", provider, duration) or provider
  local stored = type(item.metadata) == "table" and item.metadata.polish_diagnostics or nil
  local summary = polish_diagnostics.from_history_metadata(stored)
  local short = polish_diagnostics.short_summary(summary)
  if short then
    meta = string.format("%s, %s", meta, short)
  end
  return string.format("%s\t%s  [%s] %s  (%s)", item.id, ts, task, title, meta)
end

local function open_preview_buffer(text, title)
  vim.cmd("vnew")
  local bufnr = vim.api.nvim_get_current_buf()
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = bufnr })
  vim.api.nvim_set_option_value("swapfile", false, { buf = bufnr })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = bufnr })
  vim.api.nvim_buf_set_name(bufnr, title or "S2T Preview")
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, vim.split(text or "", "\n", { plain = true }))
  vim.api.nvim_set_option_value("modifiable", false, { buf = bufnr })
end

function M.show()
  local items = history.list()
  log.debug("HistoryUI", "open", { count = #items })
  local lines = {}
  for _, item in ipairs(items) do
    table.insert(lines, format_line(item))
  end

  fzf.fzf_exec(lines, {
    prompt = "S2T History> ",
    fzf_opts = {
      ["--with-nth"] = "2..",
      ["--delimiter"] = "\t",
      ["--no-multi"] = true,
    },
    preview = function(selected)
      local item = get_item_from_line(selected[1])
      if not item then
        return "No item"
      end
      local parts = {
        item.text or "",
        "",
        string.format("Task: %s", item.task_type or "raw"),
        string.format("Provider: %s", item.provider or ""),
      }
      if item.language then
        table.insert(parts, string.format("Language: %s", item.language))
      end
      if item.duration then
        table.insert(parts, string.format("Duration: %.1fs", item.duration))
      end
      if item.audio_path then
        table.insert(parts, string.format("Audio: %s", item.audio_path))
      end
      local stored = type(item.metadata) == "table" and item.metadata.polish_diagnostics or nil
      local summary = polish_diagnostics.from_history_metadata(stored)
      table.insert(parts, "")
      vim.list_extend(parts, polish_diagnostics.lines(summary, {
        title = "搜索诊断（接受时的 Agent 草稿摘要，只读）",
      }))
      return table.concat(parts, "\n")
    end,
    actions = {
      ["default"] = function(selected)
        local item = get_item_from_line(selected[1])
        if not item then
          return
        end
        log.trace("HistoryUI", "insert", { id = item.id, len = item.text and #item.text or 0 })
        local ok = buffer.insert_at_cursor(item.text or "")
        if not ok then
          buffer.yank_to_register("+", item.text or "")
          notify.warn("Buffer is not modifiable. Text copied to clipboard.")
        end
      end,
      ["ctrl-y"] = function(selected)
        local item = get_item_from_line(selected[1])
        if not item then
          return
        end
        log.trace("HistoryUI", "copy", { id = item.id, len = item.text and #item.text or 0 })
        buffer.yank_to_register("+", item.text or "")
        notify.info("Copied to clipboard")
      end,
      ["ctrl-v"] = function(selected)
        local item = get_item_from_line(selected[1])
        if not item then
          return
        end
        log.trace("HistoryUI", "preview", { id = item.id })
        open_preview_buffer(item.text or "", "S2T History Preview")
      end,
      ["ctrl-r"] = function(selected)
        local item = get_item_from_line(selected[1])
        if not item then
          return
        end
        log.info("HistoryUI", "re-transcribe", { id = item.id, audio_path = item.audio_path })
        if not item.audio_path or not fs.exists(item.audio_path) then
          notify.warn("No audio file for this item")
          return
        end
        require("s2t.core.orchestrator").transcribe_wav(item.audio_path, { local_only = true })
      end,
      ["ctrl-p"] = function(selected)
        local item = get_item_from_line(selected[1])
        if not item then
          return
        end
        log.info("HistoryUI", "polish", { id = item.id })
        require("s2t.core.orchestrator").polish_from_history(item)
      end,
      ["ctrl-d"] = function(selected)
        local item = get_item_from_line(selected[1])
        if not item then
          return
        end
        log.warn("HistoryUI", "delete prompt", { id = item.id, audio_path = item.audio_path })
        vim.ui.select({ "No", "Yes" }, { prompt = "Delete this history item? " }, function(choice)
          if choice ~= "Yes" then
            return
          end
          local deleted = history.delete(item.id)
          log.info("HistoryUI", "deleted", { id = item.id, had_audio = deleted and deleted.audio_path ~= nil })
          if deleted and deleted.audio_path then
            local cfg = require("s2t.config").get()
            if cfg.history and cfg.history.delete_audio_on_item_delete then
              fs.unlink(deleted.audio_path)
            end
          end
          notify.info("Deleted")
          vim.schedule(function()
            M.show()
          end)
        end)
      end,
    },
  })
end

return M
