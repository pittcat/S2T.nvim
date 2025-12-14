# S2T.nvim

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

1. `:S2TConfig` 打开凭证文件 `stdpath('data')/s2t/credentials.json`（首次会写入模板并设为 `0600`）
2. `:S2TRecord` 开始录音，再执行一次 `:S2TRecord` 停止并转写（会弹出确认窗口，Enter 贴入，y 复制，q 取消）
3. `:S2THistory` 打开历史列表（fzf-lua）
4. `:S2TPolish` 对选区/当前行/最近转写做 DeepSeek 处理并对比确认

## 命令

- `:S2TRecord`：开始/停止录音并转写
- `:S2TTranscribeLast`：重新转写最近一次音频
- `:S2TCancel`：取消录音/转写/DeepSeek 任务
- `:S2THistory`：历史列表（Enter 插入，`ctrl-y` 复制，`ctrl-r` 重新转写，`ctrl-d` 删除，`ctrl-p` DeepSeek 处理）
- `:S2TPolish`：DeepSeek（固定 `vibe coding`，对比窗口确认后再贴入）
- `:S2TDictionary`：术语词典管理（`ctrl-a` 新增，`ctrl-e` 编辑，`ctrl-d` 删除）
- `:S2TLogs`：查看日志
- `:S2TDebugOn` / `:S2TDebugOff`：调试日志开关（flag：`/tmp/speech-to-text-debug.flag`）
- `:S2TTraceOn` / `:S2TTraceOff`：Trace 日志开关（flag：`/tmp/speech-to-text-trace.flag`，更详细）

## 环境变量（可选）

- `S2T_DOUBAO_APP_KEY` / `S2T_DOUBAO_ACCESS_KEY`
- `S2T_DOUBAO_SECRET_KEY`（当前不使用，仅用于与 speech2text 配置对齐）
- `S2T_DEEPSEEK_API_KEY` / `S2T_DEEPSEEK_BASE_URL` / `S2T_DEEPSEEK_MODEL`
- `S2T_MINIMAX_API_KEY` / `S2T_MINIMAX_BASE_URL` / `S2T_MINIMAX_MODEL`

## credentials.json 格式

仓库内提供模板：`credentials.example.json`（请勿提交真实密钥）。

文件结构与 speech2text 保持一致（camelCase）：

```json
{
  "doubao": { "appKey": "...", "accessToken": "...", "secretKey": "..." },
  "deepseek": { "apiKey": "...", "model": "deepseek-chat", "baseUrl": "https://api.deepseek.com/v1" },
  "minimax": { "apiKey": "...", "model": "MiniMax-M2", "baseUrl": "https://api.minimaxi.com/anthropic" }
}
```

## 排错

- `:checkhealth s2t`
- macOS 录音失败：检查麦克风权限（系统设置 → 隐私与安全性 → 麦克风，给 Terminal/iTerm/Neovim 授权）
- 日志：`stdpath('data')/s2t/logs/s2t.log`
  - 日志文件在本次会话首次写入时会覆盖旧内容（便于只看本次流程）
