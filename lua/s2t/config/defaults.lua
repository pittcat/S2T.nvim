local fs = require("s2t.util.fs")

local M = {}

local function memory_data_dir()
  local home = vim.env.HOME
  if not home or home == "" then
    home = vim.fn.expand("~")
  end
  if vim.fn.has("mac") == 1 then
    return fs.join(home, "Library", "Application Support", "s2t-memory")
  end
  local xdg = vim.env.XDG_DATA_HOME
  if xdg and xdg ~= "" then
    return fs.join(xdg, "s2t-memory")
  end
  return fs.join(home, ".local", "share", "s2t-memory")
end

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
      target_scope = "context", -- "context": 只显示当前 cmux workspace 或同目录目标；"all": 显示全部
      cmux = {
        enabled = false, -- 默认关闭；关闭时不调用 cmux CLI，保持本地工作流
        cli = "cmux",
        dispatch_timeout_ms = 5000,
        claude_receiver = {
          compatibility = "strict", -- "strict" | "legacy"(显式旧协议兼容)
          backend = "python", -- "python" | "go"（Go 为公开可切换后端，默认仍为 Python）
          fallback_to_python = true,
          auto_start = true,
        },
        agent_extensions = {
          pi_cli = "pi",
          omp_cli = "omp",
        },
      },
      tmux = {
        enabled = false,       -- 默认关闭；开启后按 local_enabled / hosts 选择目标来源
        local_enabled = true,  -- 仅 output.tmux.enabled=true 时生效
        socket = nil,          -- 可选：本地命名 socket（名称或路径）；nil 使用用户默认 tmux server
        dispatch_timeout_ms = 5000,
        hosts = {},            -- { { ssh = "别名", alias = "显示名", socket = nil } }
      },
    },
    audio = {
      sox = "sox",
      segment_duration_ms = 100,
      sample_rate = 16000,
      channels = 1,
      bit_depth = 16,
      encoding = "signed-integer",
      save_audio_files = true,
      record_command = nil,
      sweep_interval_min = 30, -- 定时巡检孤儿录音文件的间隔（分钟），0 关闭
    },
    doubao = {
      -- 新版 REST API 配置
      url = "https://openspeech.bytedance.com/api/v3/auc/bigmodel/submit",
      resource_id = "volc.seedasr.auc",
      api_key = nil,  -- 新版单一 API key
      -- 旧版 WebSocket API 配置（保留以向后兼容）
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
      base_url = "https://api.deepseek.com",
      model = "deepseek-v4-pro",
      temperature = 0.7,
      max_tokens = 4096,
      reasoning_effort = "high",
      thinking = true,
    },
    ai = {
      provider = nil, -- 默认润色 provider："deepseek" | "agent" | nil（默认优先 deepseek）
    },
    agent = {
      enabled = false, -- 可选 provider；deepseek 仍为默认
      bin = "s2t-agent", -- PATH 中的命令名或路径；也可指向 .ts/.js 脚本
      bun_bin = "bun", -- 仅当 bin 以 .ts/.js 结尾时使用
      model = nil, -- 显式 agent 模型；nil -> S2T_AGENT_MODEL -> deepseek-flash（不使用 cfg.deepseek.model）
      base_url = nil, -- 可选自定义 gateway base URL（默认官方端点）
      gateway_api_key = nil, -- 自定义 gateway 凭据（可选）
      timeout_ms = 10000, -- 含排队等待的总超时
      max_parallel = 2, -- 单 Neovim 实例并发运行进程上限
      queue_limit = 4, -- 排队队列上限；排队时间计入 timeout_ms
      search = false, -- 公网术语验证授权（默认关闭）
      context = {
        model_context = false, -- 允许本地上下文片段发送给模型
        memory_terms_model = false, -- 允许 Memory 已替换词发送给模型
        kinds = {}, -- 子集 {"session","document","dictionary","project"}；空表示不提供宿主上下文能力
      },
    },
    history = {
      max_items = 500,
      delete_audio_on_item_delete = true,
    },
    memory = {
      mode = "off", -- "off" | "observe" | "active"
      bin = "s2t-memory",
      data_dir = memory_data_dir(), -- 独立于插件历史，不复用 history.json
      cli_mode = "suggest", -- CLI 请求 mode: "off" | "suggest" | "protect"（保护仅拦截当前 revision 自动规则）
      enhance = "", -- 可选 correct --enhance 逗号列表（需二进制编译对应 features，如 unicode,pinyin,spelling）
      resources_dir = "", -- 可选 --resources-dir 覆盖内嵌词表目录；空字符串使用内嵌词表
      timeout_ms = 100, -- correct 纠错超时；超时回退原文并丢弃迟到返回
      learn_timeout_ms = 2000, -- 终态 learn 异步尽力提交
      manage_timeout_ms = 5000, -- :S2TMemory 管理命令
      highlight = true, -- active 命中范围可选高亮与原文对照
      suggestions = true, -- 确认窗展示只读建议（gs 交互采纳/拒绝，写入需显式确认）
      smart_format = true, -- 确认窗 gf 智能排版预览，gu 撤销；不写入学习证据
      context = { -- P0/P1 调用方上下文（逐项 false 关闭；CLI 不扫描项目文件）
        project = true, -- 按项目根生成持久映射的 project_id；仅 CLI 确认项目已注册后才随请求发送
        document = true, -- 从当前缓冲区提取 document_terms（只读建议）
        session = true, -- 会话级临时词表（1800s 过期、64 项 LRU、随项目清空）
      },
    },
    prompts = {
      default_key = "general",
    },
    system_notify = {
      enabled = true,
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
