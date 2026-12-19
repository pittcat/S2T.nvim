local log = require("s2t.util.log")

local M = {}

local registered = false

function M.register()
  if registered then
    return
  end
  registered = true

  vim.api.nvim_create_user_command("S2TRecord", function()
    require("s2t.core.orchestrator").toggle_record()
  end, { desc = "S2T: start/stop recording and transcribe" })

  vim.api.nvim_create_user_command("S2TTranscribeLast", function()
    require("s2t.core.orchestrator").transcribe_last()
  end, { desc = "S2T: transcribe last audio file" })

  vim.api.nvim_create_user_command("S2TCancel", function()
    require("s2t.core.orchestrator").cancel()
  end, { desc = "S2T: cancel recording/transcribing" })

  vim.api.nvim_create_user_command("S2THistory", function()
    require("s2t.ui.fzf").show_history()
  end, { desc = "S2T: show transcription history" })

  vim.api.nvim_create_user_command("S2TPolish", function(opts)
    local explicit_range = nil
    if opts and opts.range == 2 and opts.line1 and opts.line2 then
      local bufnr = vim.api.nvim_get_current_buf()
      local vm = vim.fn.visualmode()
      local lt, gt = vim.fn.getpos("'<"), vim.fn.getpos("'>")
      local line2_text = vim.api.nvim_buf_get_lines(bufnr, opts.line2 - 1, opts.line2, false)[1] or ""
      if vm == "V" or lt[2] == 0 or gt[2] == 0 then
        explicit_range = {
          bufnr = bufnr,
          start_row = opts.line1 - 1,
          start_col = 0,
          end_row = opts.line2 - 1,
          end_col = #line2_text,
        }
      else
        local end_row = math.max(0, (gt[2] or opts.line2) - 1)
        local end_line = vim.api.nvim_buf_get_lines(bufnr, end_row, end_row + 1, false)[1] or ""
        local end_col = math.min(tonumber(gt[3]) or #end_line, #end_line)
        explicit_range = {
          bufnr = bufnr,
          start_row = math.max(0, (lt[2] or opts.line1) - 1),
          start_col = math.max(0, (lt[3] or 1) - 1),
          end_row = end_row,
          end_col = end_col,
        }
      end
    end
    require("s2t.core.orchestrator").polish_interactive(explicit_range)
  end, { range = true, desc = "S2T: polish/transform text via DeepSeek" })

  vim.api.nvim_create_user_command("S2TLogs", function()
    require("s2t.ui.fzf").view_logs()
  end, { desc = "S2T: view logs" })

  vim.api.nvim_create_user_command("S2TConfig", function()
    require("s2t.ui.config").open()
  end, { desc = "S2T: configure credentials and settings" })

  vim.api.nvim_create_user_command("S2TTarget", function()
    require("s2t.ui.fzf.targets").show()
  end, { desc = "S2T: bind a Claude Code/Pi/OMP cmux target for this tab" })

  vim.api.nvim_create_user_command("S2TTargetInfo", function()
    require("s2t.ui.fzf.targets").info()
  end, { desc = "S2T: show cmux target binding for this tab" })

  vim.api.nvim_create_user_command("S2TTargetClear", function()
    require("s2t.ui.fzf.targets").clear()
  end, { desc = "S2T: clear cmux target binding for this tab" })

  vim.api.nvim_create_user_command("S2TDoctor", function()
    require("s2t.core.doctor").show()
  end, { desc = "S2T: read-only receiver/cmux diagnostics" })

  vim.api.nvim_create_user_command("S2TClaudeInstall", function()
    require("s2t.core.claude_install").install()
  end, { desc = "S2T: one-time user-scope Claude receiver plugin install" })

  vim.api.nvim_create_user_command("S2TClaudeUpdate", function()
    require("s2t.core.claude_install").update()
  end, { desc = "S2T: refresh installed Claude receiver plugin copy" })

  vim.api.nvim_create_user_command("S2TClaudeRotate", function()
    require("s2t.core.claude_install").rotate()
  end, { desc = "S2T: rotate receiver credentials and refresh installed copy" })

  vim.api.nvim_create_user_command("S2TClaudeUninstall", function()
    require("s2t.core.claude_install").uninstall()
  end, { desc = "S2T: uninstall user-scope Claude receiver plugin" })

  vim.api.nvim_create_user_command("S2TPiInstall", function()
    require("s2t.core.agent_extensions").command("pi", "install")
  end, { desc = "S2T: install Pi receiver extension (requires Go hub)" })

  vim.api.nvim_create_user_command("S2TPiUninstall", function()
    require("s2t.core.agent_extensions").command("pi", "uninstall")
  end, { desc = "S2T: disable and remove Pi receiver extension" })

  vim.api.nvim_create_user_command("S2TOmpInstall", function()
    require("s2t.core.agent_extensions").command("omp", "install")
  end, { desc = "S2T: install OMP receiver extension (requires Go hub)" })

  vim.api.nvim_create_user_command("S2TOmpUninstall", function()
    require("s2t.core.agent_extensions").command("omp", "uninstall")
  end, { desc = "S2T: disable and remove OMP receiver extension" })

  vim.api.nvim_create_user_command("S2TDebugOn", function()
    log.enable_debug()
    require("s2t.ui.notify").info("S2T debug enabled")
  end, { desc = "S2T: enable debug logging" })

  vim.api.nvim_create_user_command("S2TDebugOff", function()
    log.disable_debug()
    require("s2t.ui.notify").info("S2T debug disabled")
  end, { desc = "S2T: disable debug logging" })

  vim.api.nvim_create_user_command("S2TTraceOn", function()
    log.enable_trace()
    require("s2t.ui.notify").info("S2T trace enabled")
  end, { desc = "S2T: enable trace logging" })

  vim.api.nvim_create_user_command("S2TTraceOff", function()
    log.disable_trace()
    require("s2t.ui.notify").info("S2T trace disabled")
  end, { desc = "S2T: disable trace logging" })
end

return M
