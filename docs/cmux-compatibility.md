# S2T.nvim 与 cmux 的会话兼容性验证

最近运行编号：`20261217-011917`（2026-12-17，上海时间）。  
历史运行：`20261216-225749`（首轮 U1/离线验证）。  
环境：macOS（Darwin 24.6.0），Neovim 0.13.0，cmux 0.62.2 (77) [6c203b514]，Claude Code 2.1.348，Codex CLI 0.177.4，DeepSeek `deepseek-v4-pro`，Doubao ASR。

## U1 最终结论（20261217 更新）

- **Claude Code 2.1.348：已找到并真机验证安全接收通道。** 使用 Claude Code 官方 plugin function hooks（插件目录的 `hooks/hooks.json` 引用 `"modules": ["./receiver.js"]`，模块导出 `register = on => {...}`），在既有 TUI 会话内通过 `$.prompt.read()`、`$.prompt.fill({ text, mode: "replace" })`、`$.prompt.submit({ text, asUser: true, wait: false })` 和 `$.http.fetch` 完成“同一次接收操作内校验 + 写入 + 回执”。S2T 提供本机 loopback receiver hub（`lua/s2t/output/claude_receiver_hub.py`）与插件模板（`lua/s2t/output/claude_plugin/`），`output/claude.lua` 通过本机原始 TCP HTTP（无 curl 参数、无 shell 拼接）请求 hub；生产适配器已启用（`supported=true`，`fill_supported=true`，`submit_supported=true`）。
- **Codex CLI 0.177.4：仍阻塞。** 已进一步排查插件系统、生命周期 hooks、statusline MCP provider、app-server 协议与 `codex queue`，未发现能绑定既有 TUI 会话并原子读取草稿、仅填入或提交的官方接口；`codex queue` 仍在已有未发送草稿时直接开启新轮次（违反 R6）。`output/codex.lua` 保持显式禁用（`supported=false`）。
- Pi 不在本轮验证范围，也未标为兼容。
- 真实测试只操作隔离的测试目标（独立 session id、独立 workspace、插件目录与 hub state 文件），未向非测试 Agent 会话发送输入。V1 的真实语音语料使用合成 TTS 经虚拟音频设备回环送入 `:S2TRecord`/SoX（无人工口述），在验收报告中单独注明。

## Claude Code 接收通道（已验证）

### 结构

1. `claude_receiver_hub.py setup` 生成 `0600` 的 `claude-receiver.json`（`port`、`url`、`bootstrap_token`、`control_token`）并把插件模板渲染到插件目录（目录 `0700`、文件 `0600`，替换 hub URL 与 bootstrap token 占位符）。
2. `claude_receiver_hub.py serve --state-file <path>` 只监听 `127.0.0.1:<port>`，快速登记控制回执与可选的 `--test-faults` 错误注入（生产不启用）。
3. 目标会话以 `claude --plugin-dir <plugin_dir>` 启动；插件的 `session.start` 钩子启动 150ms 轮询。首次 `POST /register` 携带 bootstrap token，hub **在请求连接仍打开时** 用 `lsof -nP -iTCP:<client_port> -sTCP:ESTABLISHED -Fpcu` 解析客户端 PID，校验 `uid` 为当前用户、`~/.claude/sessions/<pid>.json` 为 `interactive` 且 `sessionId` 有效，并用 `ps eww -p <pid>` 只读取 `CMUX_SURFACE_ID` / `CMUX_WORKSPACE_ID` / `CMUX_TAB_ID`，建立 `pid + sessionId + surface/workspace` 绑定并下发随机会话 token。
4. Neovim 的 `output/claude.lua` 读取 `stdpath("data")/s2t/claude-receiver.json`（或 `output.cmux.claude_receiver.state_file/url/token/timeout_ms`），发送 `POST /request`（控制 token 放在 `X-S2T-Control-Token` 头部，正文只在内存 HTTP body 中），请求含唯一 `request_id`、`target_version`、`action`、`text` 与目标 `session_id/surface_id/workspace_id`。
5. hub 仅向绑定且存活的会话投递一次 `next`；插件在同一个处理函数内完成：
   - 忙碌/对话进行中：`busy || turnActive` 时拒绝 `busy`（`turn.start`/`turn.complete`、`prompt.submit` 维护状态；授权弹窗期间回合处于 active，同样拒绝）。
   - 仅填入：`$.prompt.read()` 非空则拒绝 `draft_present`；调用 `$.prompt.fill({ text, mode: "replace" })`，再次 `$.prompt.read()` 确认 `after.text === 请求 text` 才返回 `filled`，不触发新回合。
   - 提交：草稿为空后调用 `$.prompt.submit({ text, asUser: true, wait: false })`，确认返回的 `origin.kind === "plugin"` 才返回 `submitted`；真实用户角色进入 transcript，来源标记为 `{kind:"plugin", name:"s2t-claude-receiver", asUser:true}`，UI 显示 “Prompt from the s2t-claude-receiver plugin”；不是跨会话 peer 消息，不需要人工审批。
   - 结果通过 `POST /result` 只回传 `request_id/target_version/action/ok/status/definite/code` 等元数据（不回传正文）；hub 校验 token 与请求匹配后唤醒等待中的控制请求。
6. 超时/断开语义：请求未投递到插件前超时为明确失败（`target_timeout`）；已投递后无回执为 `unknown`（`receipt_lost`，`definite=false`），不自动重试；投递前 hub 不可达为明确失败 `hub_unavailable`。退出/会话替换后 hub 的 PID/注册表校验与心跳使目标立即不可用；同 PID 重新注册会把旧在途请求标为未知，不会静默重试。
7. 依赖与本机约束：hub 必须运行且目标需在 cmux 内（有 `CMUX_SURFACE_ID`）并用 `--plugin-dir` 加载渲染后的插件；Claude Code 2.1.348 的 plugin function hooks 属于版本敏感接口，旧版本无此能力时适配器会以明确失败拒绝写入。插件 HTTP 请求带 2s 超时兜底；hub 重启后插件自动重新登记。凭据、正文不进入 hub 日志或进程参数；hub 在投递后清除 pending 中的正文，不保留会话消息历史；状态文件/插件文件仅当前用户可读写。

### 复现与启用

```sh
# 1) 生成 0600 状态文件并渲染插件目录（默认 stdpath("data")/s2t/）
python3 lua/s2t/output/claude_receiver_hub.py setup
# 可选：--state-file <path> --plugin-dir <dir> --port <port>

# 2) 启动本机 loopback hub（前台运行；生产不要加 --test-faults）
python3 lua/s2t/output/claude_receiver_hub.py serve \
  --state-file "$HOME/.local/share/nvim/s2t/claude-receiver.json"

# 3) 在 cmux 内启动目标 Claude Code，并加载渲染后的插件
claude --plugin-dir "$HOME/.local/share/nvim/s2t/claude-receiver-plugin"
```

在 Neovim 中启用 `output.cmux.enabled = true`，`:S2TTarget` 绑定目标后使用确认浮窗的 `Enter` / `Ctrl-S`。可选配置项：

```lua
output = {
  cmux = {
    enabled = true,
    dispatch_timeout_ms = 5000,
    claude_receiver = {
      -- state_file = "/custom/path/claude-receiver.json",
      -- url = "http://127.0.0.1:39271",
      -- token = "<control_token>",
      timeout_ms = 4400,
    },
  },
}
```

## Codex CLI 0.177.4 阻塞项（已排查）

| 核对项 | 证据与结论 |
|---|---|
| 身份 | 隔离 `CODEX_HOME` 启动真实 TUI；线程 id 只在本地 session/queue 存储与 rollout；协议层无 Surface UUID 绑定；本插件以实时进程 identity `pid:<pid>` + 进程环境 `CMUX_SURFACE_ID` 映射候选。 |
| `codex queue` | `codex queue --thread <id> --message <text>` 只返回 “Queued message ...”，无动作完成回执；真实测试在 composer 保留 `DRAFT-保留不发送` 时仍直接开启并完成新用户轮次（rollout：queued user 15:12:19.430Z、assistant 15:12:21.341Z；草稿 15:12:53.413Z 才提交），违反 R5/R6。 |
| 插件/扩展 | `codex plugin` 仅市场/安装管理；`plugins`/`hooks` 稳定特性只提供生命周期 hooks（`UserPromptSubmit`、`PreToolUse`、`PostToolUse`、`SessionStart` 等命令/MCP/agent 处理器），没有 composer 读取/填入/提交接口，也没有空闲可触发的会话内接收函数模块（不等同 Claude Code 的 plugin function hooks）。 |
| statusline provider | `tui_extensions_statusline` 为实验且未启用；其状态 provider 是只读 MCP `resources/read`（`com.openai/codex-statusline-state`），只读取账户/应用/配置/线程状态，不能读写 composer 或注入用户消息。 |
| app-server / `--remote` | 生成的 app-server v2 JSON Schema 没有 composer/draft 字段（`ThreadStartParams`、`TurnStartParams`、`QueuedSubmission` 等）；`--remote` TUI 的 composer 仍在 TUI 客户端内部，服务端无填充/读取草稿通知；自建客户端只能启动新会话（KTD2 规定仅支持启动新会话的接口不合格）。 |
| 当前判定 | 填入和提交均阻塞；未找到安全接收通道。 |

**Codex 解除阻塞所需上游能力**：在既有交互 TUI 会话内提供官方扩展/接收接口，能在同一次操作内读取 composer 草稿与空闲/忙碌/授权弹窗状态，原子执行仅填入或提交，并返回匹配 `request_id/version/action` 的回执；退出、会话替换、草稿非空、忙碌、授权中必须明确拒绝，不能排队、扣留或唤醒。当前 `codex queue` 与只读 statusline/hooks 不满足。

## 定位与预览边界（已验证）

- 本机 cmux 进程和 Unix socket 均存在；`cmux ping` 返回 `PONG`；`cmux --json --id-format uuids tree --all` 可稳定解析窗口、工作区、Pane、Surface UUID、标题与 selected/active 状态。真实检查必须在 cmux 终端内运行。
- 真实 `cmux trigger-flash --workspace <uuid> --surface <uuid>` 对可见目标执行后，逐帧 `screencapture -l <window>` 在目标 Pane 边框观察到高亮变化并恢复；非目标 Pane 无该高亮。前后 `cmux identify --json` 的 focused workspace/surface 一致，未切换焦点或工作区。
- 本机 cmux 0.62.2 CLI 与 `capabilities` 方法列表没有 agent message 命令或方法；只有 `surface.trigger_flash` / `surface.send_text` / `surface.send_key`。`cmux send` 会把字面 `\n` 转为 CR，禁止用于投递。标题、屏幕文字、进程名与健康状态均不能替代写入瞬间的输入状态校验。
- 插件只执行结构化 `tree` 读取与 `trigger-flash`，没有 focus/select 命令。隐藏目标、拓扑读取失败、重复短编号、目标移走或身份变化均显式标明且不会隐式重绑；真实目标可见闪烁与隐藏/闪烁失败提示见验收证据。

## 插件当前行为

- `output.cmux.enabled` 默认 `false`；关闭时启动、本地转写、复制、取消与选区润色不调用 cmux CLI，原快捷键与本地粘贴行为不变。
- 开启后 `:S2TTarget` / `:S2TTargetInfo` / `:S2TTargetClear` 可绑定/查看/清除当前 Tabpage 目标；绑定按 Tabpage 保存，关闭标签页会清理绑定并撤销未提交授权。
- 带绑定的确认浮窗把目标与状态显示在浮窗边框（不属于正文），支持 `Tab` 临时切换、`f` 重闪、普通模式 `Enter` 提交、普通/插入模式 `Ctrl-S` 仅填入、`y` 复制、`p` 润色、`q` 取消与插入模式 `Enter` 换行；等待回执时禁用改投并屏蔽重复确认，失败解锁保留正文与目标，结果未知提示先核对接收端并禁止自动重试，编辑正文后解除未知锁定并允许重新确认。
- 本地选区润色：`:S2TPolish` 注册为 range 命令，从可视选择执行时使用真实选区（含 `v$` 等字符/行选择）替换所选范围；无选区时仍按最近转写/当前行本地流程处理。
- Claude 适配器已启用；无本地 hub 状态文件或插件未加载时返回明确失败（`receiver_not_configured` / `target_unavailable` / `hub_unavailable`），不进行裸终端写入。Codex 适配器继续返回 `unsupported_channel`。

## 复现

```sh
# 全部离线单元/集成/headless E2E 套件（含本地 loopback 适配器协议测试，失败返回非零）
nvim --headless -u tests/minimal_init.lua -l tests/run.lua

# 仅 U1 离线协议模拟
nvim --headless -u tests/minimal_init.lua -l tests/e2e/session_capabilities.lua

# cmux CLI 线协议捕获（私有临时 socket，不接触真实目标）
python3 tests/e2e/cmux_wire.py

# 在 cmux 内做只读连通性/拓扑探测
S2T_CMUX_PROBE=1 nvim --headless -u tests/minimal_init.lua -l tests/run.lua

# 显式启用离线套件中的真实 cmux 只读拓扑检查（不做远端投递）
S2T_CMUX_LIVE=1 nvim --headless -u tests/minimal_init.lua -l tests/e2e/cmux.lua

# Claude 插件静态校验（可选，需要本机 claude CLI）
python3 lua/s2t/output/claude_receiver_hub.py setup \
  --state-file /tmp/s2t-state.json --plugin-dir /tmp/s2t-plugin
claude plugin validate /tmp/s2t-plugin --json
```

实时验证记录与逐用例判定见 `docs/acceptance/20261217-011917/report.md`（历史首轮见 `docs/acceptance/20261216-225749/report.md`）；测试协议与记录模板见 `tests/e2e/voice.md`、`tests/e2e/report-template.md`。
