local fs = require("s2t.util.fs")

local M = {}

function M.get()
  local data_dir = vim.fn.stdpath("data")
  local base_dir = fs.join(data_dir, "s2t")

  return {
    version = 1,
    paths = {
      base_dir = base_dir,
      config_file = fs.join(base_dir, "config.json"),
      credentials_file = fs.join(base_dir, "credentials.json"),
      history_file = fs.join(base_dir, "history.json"),
      prompts_file = fs.join(base_dir, "prompts.json"),
      dictionary_file = fs.join(base_dir, "dictionary.json"),
      audio_dir = fs.join(base_dir, "audio"),
      logs_dir = fs.join(base_dir, "logs"),
      log_file = fs.join(base_dir, "logs", "s2t.log"),
    },
    debug = {
      flag_file = "/tmp/speech-to-text-debug.flag",
      trace_flag_file = "/tmp/speech-to-text-trace.flag",
      level = "DEBUG",
    },
    ui = {
      fzf_lua = true,
      nui = true,
      notify = true,
    },
    output = {
      insert = true,
      replace_selection = false,
      yank_register = "+",
      yank = false,
    },
    audio = {
      sox = "sox",
      segment_duration_ms = 200,
      sample_rate = 16000,
      channels = 1,
      bit_depth = 16,
      encoding = "signed-integer",
      save_audio_files = true,
      record_command = nil,
    },
    doubao = {
      url = "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async",
      resource_id = "volc.bigasr.sauc.duration",
      app_key = nil,
      access_key = nil,
      secret_key = nil,
      language = "auto",
      enable_itn = true,
      enable_punctuation = true,
    },
    bridge = {
      python = "python3",
      script = "lua/s2t/bridge/doubao_bridge.py",
    },
    deepseek = {
      enabled = true,
      api_key = nil,
      base_url = "https://api.deepseek.com/v1",
      model = "deepseek-chat",
      temperature = 0.7,
      max_tokens = 0,
    },
    minimax = {
      enabled = false,
      api_key = nil,
      base_url = "https://api.minimaxi.com/anthropic",
      model = "MiniMax-M2",
      temperature = 0.7,
      max_tokens = 2048,
    },
    history = {
      max_items = 500,
      delete_audio_on_item_delete = true,
    },
    prompts = {
      default_key = "general",
    },
    system_notify = {
      enabled = vim.fn.has("mac") == 1,
      backend = "terminal-notifier",
      sound = "Glass",
      title_prefix = "S2T.nvim",
      include_path = false,
      speak = false,
      voice = nil,
      terminal_notifier = {
        ignore_dnd = true,
        sender = "com.apple.Terminal",
        group = "s2t.nvim",
        activate = "com.apple.Terminal",
      },
    },
  }
end

return M
