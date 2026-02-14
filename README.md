# S2T.nvim

[English](README.md) | [中文](README.zh.md)

Neovim 内一键录音（SoX）→ 豆包 ASR 转写（Python bridge）→（可选）DeepSeek（vibe coding）处理，并提供历史/词典/日志（fzf-lua）与浮窗交互（nui.nvim）。

## 依赖

- 必需：`sox`、`python3`、`curl`
- 推荐插件依赖：
  - `ibhagwan/fzf-lua`（历史/词典/日志 UI）
  - `MunifTanjim/nui.nvim`（录音/进度/对比浮窗）
  - `rcarriga/nvim-notify`（可选通知增强）

## 安装（lazy.nvim）

```lua
{
  "pittcat/S2T.nvim",
  dependencies = {
    "ibhagwan/fzf-lua",
    "MunifTanjim/nui.nvim",
    "rcarriga/nvim-notify",
  },
  config = function()
    require("s2t").setup({
      -- 可选覆盖配置
    })
  end,
}
```

## 快速开始

1. 运行 `:S2TConfig` 打开凭证文件 `stdpath('data')/s2t/credentials.json`（首次运行会自动创建模板并设为 `0600` 权限）。
2. 运行 `:S2TRecord` 开始录音，再次运行 `:S2TRecord` 停止并转写。
3. 在弹窗中确认结果：`Enter` 贴入，`y` 复制，`q` 取消。
4. 运行 `:S2THistory` 查看可搜索的历史列表。
5. 运行 `:S2TPolish` 对选区/当前行/最近转写结果进行 DeepSeek 处理。

## 命令

- `:S2TRecord`：开始/停止录音并转写
- `:S2TTranscribeLast`：重新转写最近一次音频
- `:S2TCancel`：取消录音/转写/DeepSeek 任务
- `:S2THistory`：历史列表（`Enter` 插入，`Ctrl-y` 复制，`Ctrl-r` 重新转写，`Ctrl-d` 删除，`Ctrl-p` DeepSeek）
- `:S2TPolish`：DeepSeek `vibe coding` 工作流，带对比确认
- `:S2TDictionary`：术语词典管理（`Ctrl-a` 添加，`Ctrl-e` 编辑，`Ctrl-d` 删除）
- `:S2TLogs`：查看日志
- `:S2TDebugOn` / `:S2TDebugOff`：调试日志开关（标志文件：`/tmp/speech-to-text-debug.flag`）
- `:S2TTraceOn` / `:S2TTraceOff`：追踪日志开关（标志文件：`/tmp/speech-to-text-trace.flag`）

## 环境变量（可选）

- `S2T_DOUBAO_API_KEY`（新版 REST API）
- `S2T_DOUBAO_APP_KEY` / `S2T_DOUBAO_ACCESS_KEY`（兼容旧版 WebSocket）
- `S2T_DOUBAO_SECRET_KEY`（当前未使用；保留以对齐 speech2text 配置）
- `S2T_DEEPSEEK_API_KEY` / `S2T_DEEPSEEK_BASE_URL` / `S2T_DEEPSEEK_MODEL`

## credentials.json 格式

模板文件位于仓库：`credentials.example.json`（请勿提交真实密钥）。

```json
{
  "doubao": { "apiKey": "..." },
  "deepseek": { "apiKey": "...", "model": "deepseek-coder", "baseUrl": "https://api.deepseek.com/v1" }
}
```

## 文档

- 英文索引：`docs/README.md`
- 中文索引：`docs/README.zh.md`
- Vim 帮助：`doc/s2t.txt`（英文标签）、`docs/help.md`（英文指南）、`docs/help.zh.md`（中文指南）

## 故障排除

- 运行 `:checkhealth s2t`
- macOS 麦克风问题：在系统设置中为 Terminal/iTerm/Neovim 授予麦克风权限
- 日志文件：`stdpath('data')/s2t/logs/s2t.log`
  - 为更清晰的调试，每个会话首次写入时会覆盖文件
