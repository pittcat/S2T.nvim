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

  vim.api.nvim_create_user_command("S2TPolish", function()
    require("s2t.core.orchestrator").polish_interactive()
  end, { desc = "S2T: polish/transform text via DeepSeek" })

  vim.api.nvim_create_user_command("S2TDictionary", function()
    require("s2t.ui.fzf").manage_dictionary()
  end, { desc = "S2T: manage term dictionary" })

  vim.api.nvim_create_user_command("S2TLogs", function()
    require("s2t.ui.fzf").view_logs()
  end, { desc = "S2T: view logs" })

  vim.api.nvim_create_user_command("S2TConfig", function()
    require("s2t.ui.config").open()
  end, { desc = "S2T: configure credentials and settings" })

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
