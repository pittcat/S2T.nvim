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

## cmux targets (disabled by default)

`output.cmux.enabled` defaults to `false`. When disabled or when the current tabpage has no binding, S2T.nvim never invokes the cmux CLI, and local paste, copy, cancel, polish, and all original keymaps remain unchanged.

```lua
require("s2t").setup({
  output = {
    cmux = {
      enabled = false,          -- enable target selection/preview inside cmux
      cli = "cmux",
      dispatch_timeout_ms = 5000,
      -- Optional Claude receiver settings (state file defaults to stdpath("data")/s2t/claude-receiver.json):
      -- claude_receiver = {
      --   state_file = "...",
      --   backend = "python",              -- "python" | "go"; Go binary built via scripts/build-receiver-hub.sh
      --   go_binary = "~/.local/share/nvim/s2t/bin/s2t-receiver-hub",
      --   fallback_to_python = true,
      --   auto_start = true,
      --   compatibility = "strict",        -- explicit "legacy" only for old manual v1 hub
      --   timeout_ms = 4400,
      -- },
    },
  },
})
```

Commands available when enabled:

- `:S2TClaudeInstall` / `:S2TClaudeUpdate` / `:S2TClaudeRotate` / `:S2TClaudeUninstall`: explicit one-time user-scope Claude Code plugin install, refresh, credential rotation (restart affected sessions), and uninstall. Installation is never automatic; unrelated plugins/settings and manual `--plugin-dir` copies are preserved.
- `:S2TDoctor`: read-only diagnostics (receiver state, blocking reason, next step, hub instance and registered sessions; never starts a service or prints secrets; visible even when `ui.notify=false`)
- `:S2TTarget`: choose and bind a Claude Code / Codex terminal target for the current tabpage (shows workspace, terminal name, short id, and receiver readiness; hidden/unregistered/stale targets keep their row for troubleshooting and are blocked from mis-delivery; bindings are per tabpage and cleaned up when a tab closes)
- `:S2TTargetInfo`: show the current tabpage target, visibility, receiver status, blocking reason, and next step
- `:S2TTargetClear`: clear the current tabpage binding and revoke unsubmitted remote authorization for that page

A bound confirmation popup shows target and state in the popup border (never in the text body):

- Normal mode `Enter`: submit the final text once; `Ctrl-S` (normal or insert mode): fill only; insert-mode `Enter` keeps newlines
- Normal mode `Tab`: temporarily switch this request's target without changing the tab's default binding; `f`: re-flash; `y`: copy; `p`: polish; `q` / `Esc`: cancel
- Hidden targets and flash failures are reported explicitly; the plugin never changes cmux focus/workspace, and never falls back to another session or the originating buffer
- While sending, duplicate confirmation and target changes are blocked; explicit failure unlocks and keeps text and target; unknown results ask you to verify the receiver first, forbid automatic retry, and allow re-confirmation after editing
- History replay (`Ctrl-r`) and standalone selection/history polish stay local

**Version limits and receiver status**: topology, target selection, visible flashing, and focus preservation are verified on cmux 0.62.2, Claude Code 2.1.348, and Codex CLI 0.177.4.

- **Claude Code (2.1.352 user-scope install verified; 2.1.348 live matrix verified)** uses the official in-session plugin function hooks plus a local loopback receiver hub. One-time user-scope install (explicit command, affects all projects; existing Claude sessions need a restart to load the plugin):

  ```vim
  :S2TClaudeInstall
  ```

  Or from shell: `python3 lua/s2t/output/claude_receiver_hub.py install`. After enabling `output.cmux.enabled`, ordinary `claude` launches register automatically; S2T starts one shared per-user hub on demand and stops it when idle/disabled. The protocol v2 hub uses signed HMAC-SHA256 requests without sending long-term secrets, challenge-proof instance verification, same-connection server proof before prompt text is written, long polling with exponential backoff, per-session draft/busy guards, matched receipts, and unknown-result semantics without automatic retry. Backends: optimized Python (default) and optional Go built with `scripts/build-receiver-hub.sh` (`backend = "go"`, same wire protocol, automatic fallback reports reason and recovers Python). State `0600`/dir `0700`, installed copy `0700/0600`; tokens and prompt text are never logged or placed in process arguments.

  Manual `--plugin-dir` compatibility remains available: `claude_receiver_hub.py setup` renders a plugin directory and `serve --state-file …` runs a manual hub; launch `claude --plugin-dir <rendered-plugin-dir>`. Explicit `compatibility="legacy"` is required for old v1 wire auth.
- **Codex CLI 0.177.4 remains blocked**: no in-session composer read/fill/submit API was found; `codex queue` starts a new turn even while a draft is present and has no fill-only or matched action receipt. The Codex adapter stays explicitly disabled.

See `docs/claude-receiver-protocol.md`, `docs/cmux-compatibility.md`, `docs/acceptance/claude-receiver-performance.md`, and the latest live matrix report `docs/acceptance/20261217-011917/report.md`. The offline suite never touches real cmux or cloud services:

```sh
nvim --headless -u tests/minimal_init.lua -l tests/run.lua
```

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
  "deepseek": { "apiKey": "...", "model": "deepseek-v4-pro", "baseUrl": "https://api.deepseek.com" }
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
