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

1. `:S2TConfig` 打开凭证文件 `stdpath('data')/s2t/credentials.json`（首次会写入模板并设为 `0600`）
2. `:S2TRecord` 开始录音，再执行一次 `:S2TRecord` 停止并转写
3. 转写确认窗口：`Enter` 贴入，`y` 复制，`q` 取消
4. `:S2THistory` 打开历史列表（fzf-lua）
5. `:S2TPolish` 对选区/当前行/最近转写做 DeepSeek 处理并对比确认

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

## cmux 目标（默认关闭）

`output.cmux.enabled` 默认为 `false`。关闭或当前 Tabpage 没有绑定时，插件不调用 cmux CLI，本地粘贴、复制、取消、润色和原快捷键保持不变。

```lua
require("s2t").setup({
  output = {
    cmux = {
      enabled = false,          -- 设为 true 后在 cmux 终端内启用目标选择/预览
      cli = "cmux",
      dispatch_timeout_ms = 5000,
      -- 可选 Claude 接收端覆盖项（默认读取 stdpath("data")/s2t/claude-receiver.json）：
      -- claude_receiver = { state_file = "...", url = "http://127.0.0.1:39271", token = "...", timeout_ms = 4400 },
    },
  },
})
```

开启后可用的命令：

- `:S2TTarget`：在当前 Tabpage 选择并绑定 Claude Code / Codex 终端目标（显示工作区、终端名与 8 位短标识；隐藏目标会明确标注原因；同一会话中每个 Tabpage 独立绑定，关页自动清理）
- `:S2TTargetInfo`：刷新并查看当前 Tabpage 的目标、可见性与隐藏/失效原因
- `:S2TTargetClear`：清除当前 Tabpage 绑定，同时撤销该页尚未提交的远端授权

带目标的确认浮窗会把目标和状态显示在浮窗边框（不进入正文）：

- 普通模式 `Enter`：提交最终文本一次；`Ctrl-S`（普通或插入模式）：只填入；插入模式 `Enter` 保留换行
- 普通模式 `Tab`：临时切换本次请求目标（不改变该页默认绑定）；`f`：重闪目标；`y`：复制；`p`：润色；`q` / `Esc`：取消
- 隐藏目标或闪烁失败会在边框与通知中明确提示，全程不主动切换焦点或工作区；不会自动重投当前焦点或其他会话
- 发送中屏蔽重复确认并禁用改投；明确拒绝/失败会解锁并保留正文与目标；结果未知时提示先核对接收端，禁止自动重试，修改正文后可重新确认
- 历史回放（`Ctrl-r`）与独立的选区/历史润色保持本地行为

**版本限制与接收端状态**：已在 cmux 0.62.2、Claude Code 2.1.348、Codex CLI 0.177.4 上验证拓扑、目标选择、可见闪烁与焦点不变。

- **Claude Code 2.1.348** 已通过官方会话内插件 function hooks + 本机 loopback 接收端 hub 支持。先生成插件并启动仅监听 127.0.0.1 的 hub（`0600` 状态文件位于 `stdpath("data")/s2t/claude-receiver.json`），再在 cmux 内用 `--plugin-dir` 启动目标会话：

  ```sh
  python3 lua/s2t/output/claude_receiver_hub.py setup
  python3 lua/s2t/output/claude_receiver_hub.py serve \
    --state-file "$HOME/.local/share/nvim/s2t/claude-receiver.json"
  claude --plugin-dir "$HOME/.local/share/nvim/s2t/claude-receiver-plugin"
  ```

  接收端绑定当前 Claude PID/会话注册表与 `CMUX_SURFACE_ID`，在会话内拒绝忙碌/授权弹窗与非空草稿，校验仅填入逐字一致并返回匹配回执，退出或替换会话即拒绝，丢回执标为未知且不自动重试；提交消息保留用户角色并标记插件来源（`asUser: true`）。凭据与正文不进入日志或进程参数。
- **Codex CLI 0.177.4 仍阻塞**：未找到既有 TUI 会话内读取草稿/仅填入/提交的官方接口；`codex queue` 在已有草稿时仍开启新轮次且无动作回执，Codex 适配器保持显式禁用。

详见 `docs/cmux-compatibility.md` 与最新验收报告 `docs/acceptance/20261217-011917/report.md`（Claude 真机 V1–V10 已验证；Codex V1–V10 阻塞）。离线测试不访问真实 cmux 或云端：

```sh
nvim --headless -u tests/minimal_init.lua -l tests/run.lua
```

## 环境变量（可选）

- `S2T_DOUBAO_API_KEY`（新版 REST API）
- `S2T_DOUBAO_APP_KEY` / `S2T_DOUBAO_ACCESS_KEY`（旧版 WebSocket 兼容）
- `S2T_DOUBAO_SECRET_KEY`（当前不使用，仅用于与 speech2text 配置对齐）
- `S2T_DEEPSEEK_API_KEY` / `S2T_DEEPSEEK_BASE_URL` / `S2T_DEEPSEEK_MODEL`

## credentials.json 格式

仓库内提供模板：`credentials.example.json`（请勿提交真实密钥）。

```json
{
  "doubao": { "apiKey": "..." },
  "deepseek": { "apiKey": "...", "model": "deepseek-v4-pro", "baseUrl": "https://api.deepseek.com" }
}
```

## 文档导航

- 英文文档索引：`docs/README.md`
- 中文文档索引：`docs/README.zh.md`
- Vim 帮助：`doc/s2t.txt`（英文标签帮助）、`docs/help.md`（英文说明）、`docs/help.zh.md`（中文说明）

## 排错

- `:checkhealth s2t`
- macOS 录音失败：检查麦克风权限（系统设置 -> 隐私与安全性 -> 麦克风，给 Terminal/iTerm/Neovim 授权）
- 日志：`stdpath('data')/s2t/logs/s2t.log`
  - 日志文件在本次会话首次写入时会覆盖旧内容（便于只看本次流程）
