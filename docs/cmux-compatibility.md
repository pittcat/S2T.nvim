# S2T.nvim 与 cmux / Claude Code 接收端兼容性

本文件说明当前实现、启用方式和验证边界。协议细节见 `docs/claude-receiver-protocol.md`，
性能与测量报告见 `docs/acceptance/claude-receiver-performance.md`；历史真机矩阵报告见
`docs/acceptance/20261217-011917/report.md`（Claude 2.1.348 V1–V10 通过）与
`docs/acceptance/20261216-225749/report.md`。

环境参考：macOS（Darwin 24.6.0，arm64），Neovim 0.13.0，cmux 2.0.0 nightly (5063012277301)，Claude Code
2.1.352（用户级安装 hook 实测）/ 2.1.348（历史真机矩阵），Python 3.14.7，Go 1.26.1，
Node 24.22.1，Codex CLI 0.179.0（本轮 U1 真机实测，支持已放弃）/ 0.177.4（历史记录）/
0.160.0（命令与协议 schema 核对）。

## 当前状态

- **Claude Code：可用。** 用户主动执行一次 `:S2TClaudeInstall`（或
  `python3 lua/s2t/output/claude_receiver_hub.py install`）后，普通 `claude` 启动（无需
  `--plugin-dir`）会通过官方 plugin function hooks 加载本机接收插件；`output.cmux.enabled=true`
  的 Neovim 按需拉起同一用户共享的单个 Hub。`tests/e2e/claude_install.py` 在隔离
  `CLAUDE_CONFIG_DIR` 下实测了用户级安装副本的 function hook 注册、Hub 未启动后的自动恢复、
  跨两个项目普通启动、未加载插件会话保持未注册并在诊断中显示“未注册/下一步”、TUI 草稿填入。
- **Codex：支持已放弃。** 插件不提供 Codex 投递；仅保留诊断与明确拒绝。0.179.0 隔离
  `CODEX_HOME` 真实 TUI + 专用 `codex app-server` 复测：`turn/start` 与 `thread/queue/add`
  能把外部轮次带到原窗口显示，但不检查 composer 草稿（草稿保留的同时直接开始新轮次）；
  `codex queue --message` 仍把正文放进进程 argv、仅返回排队编号且无匹配完成回执；
  app-server 协议没有 composer/draft 方法，同 PID 切换线程后旧线程仍可被外部投递而当前窗口
  不显示。0.160.0 的 schema 同样无 composer 方法。详见 `tests/e2e/codex.md`。适配器保持显式
  禁用（填入/完整提交/仅发送均不开放），也不计划提供仅发送模式。
- **旧协议兼容：** 手动 `claude_receiver_hub.py setup` + `serve --state-file …` +
  `claude --plugin-dir <rendered-plugin-dir>` 仍可用；旧 v1 线协议仅在显式配置
  `output.cmux.claude_receiver.compatibility = "legacy"` 且手动 Hub 带 `--legacy-compat`
  时接受，严格模式不会自动降级。

## 启用与生命周期

1. 在 Neovim 中启用并完成一次性安装（显式命令，安装到用户作用域、对所有项目生效；说明跨项目
   影响，Claude 的信任确认仍由官方 CLI 管理）：

   ```vim
   :S2TClaudeInstall
   ```

   或命令行：

   ```sh
   python3 lua/s2t/output/claude_receiver_hub.py install
   ```

2. 配置 `output.cmux.enabled = true`（默认 `false`；关闭时不调用 cmux CLI、不安装、不拉起
   服务、不发出远端请求，本地录音/粘贴/复制/润色保持原行为）。
3. 新启动或重启 cmux 内的 `claude` 会话（已有会话需重启才会加载新插件），打开
   `:S2TTarget` 即可看到接收状态。Hub 在首次查目标或已绑定发送前按需启动，多个 Neovim /
   多个 Claude 会话共享同一 PID；关闭单个编辑器不中断其他窗口；服务崩溃或退出后下次使用自动
   恢复。插件在非 cmux 终端收到 `not_in_cmux` 后停止本会话注册；Hub 暂不可达时指数退避并在
   恢复后自动重新注册。
4. 其他显式管理命令：

   - `:S2TClaudeUpdate`：按当前凭据/模板刷新安装副本（提示重启受影响会话）。
   - `:S2TClaudeRotate`：轮换 bootstrap/control 凭据，停止已验证自管 Hub、刷新安装副本并
     提示重启；旧令牌在新 Hub 上失效。
   - `:S2TClaudeUninstall`：卸载用户作用域插件与本地 marketplace；保留无关设置、状态文件与
     手动兼容副本。
   - `:S2TDoctor`：只读诊断（不会启动服务、不输出密钥/正文）；`ui.notify=false` 时三个
     Target 命令与 Doctor 仍通过可见命令回显输出。
   - `:S2TClaudeUninstall` 不删除状态文件（除非显式 `--purge-state`）。

配置项（`output.cmux.claude_receiver`）：

```lua
require("s2t").setup({
  output = {
    cmux = {
      enabled = true,
      dispatch_timeout_ms = 5000,
      claude_receiver = {
        -- state_file = "/custom/claude-receiver.json", -- 默认 stdpath("data")/s2t/
        backend = "python",           -- "python" | "go"
        -- go_binary = "~/.local/share/nvim/s2t/bin/s2t-receiver-hub",
        fallback_to_python = true,
        auto_start = true,
        compatibility = "strict",     -- 仅旧版手动 v1 Hub 才用 "legacy"
        -- timeout_ms = 4400,
        -- hub_script = "...", go_binary = "...", claude_config_dir = "...",
        -- claude_cli = "...", marketplace_dir = "...",
      },
    },
  },
})
```

`url` / `token` 直连覆盖只属于显式 legacy 模式。状态文件缺失/权限不安全/损坏/旧协议分别产生
`unconfigured` / `state_insecure` / `state_corrupt` / `legacy_state` 诊断，不覆盖凭据。

## 接收状态与安全

- 选择器、`:S2TTargetInfo` 与 `:S2TDoctor` 展示并区分：集成禁用、无配置、Hub 不可达/未启动、
  状态或端口冲突（未知监听者，不杀进程也不发送令牌）、服务身份不匹配、未注册、会话身份失效
  （含同窗口重启后旧绑定 `session_replaced`）、隐藏、已连接。不可用行保留用于排错；选择器
  阻止绑定非 `connected` 目标，Hub 在发送时再次核验身份与拓扑；确认框在目标忙碌、出现草稿或
  隐藏时保留原文且不重试。最终授权以发送时最新拓扑与接收端检查为准，`Tab` 临时切换不改默认
  绑定。
- 安装产物（插件副本）只含注册 URL 与 bootstrap 凭据；`control_token` 只留在 `0600` 状态
  文件。实际安装副本权限收紧并校验为目录 `0700`/文件 `0600`，无法保证时中止安装；拒绝覆盖
  非本插件目录。安装前运行 `claude plugin validate`，安装后确认 hook 副本存在且无未渲染占位符。
- 协议 v2 所有请求使用 HMAC-SHA256 签名（nonce/时间戳/角色/路径/正文哈希），不在线路上传输
  长期密钥；`/health` 以挑战证明实例身份；Lua 控制端发送正文前在**同一连接**上校验服务端
  100 Continue 证明，端口易主时替代进程拿不到正文或长期密钥。会话凭据短期有效，注册同 PID
  刷新保留在途请求；退出/替换的会话不会被静默重试，确认前超时为明确失败 `target_timeout`，
  领取后丢回执为未知 `receipt_lost`，未知结果禁止自动重试。
- 会话列表通过一次批量 `/status` 读取并在锁外等待；长轮询使用条件变量/Varint 等待通道，
  每会话至多一个等待请求，唤醒只针对被选中的会话，任务早于等待到达也只领取一次。
- 凭据、转写内容和完整进程环境不进入日志、参数或诊断输出；Hub 投递后立即清除 pending 正文，
  `/status` 不返回正文或令牌。

## 可选 Go 后端与回退

```sh
scripts/build-receiver-hub.sh   # 默认输出 ~/.local/share/nvim/s2t/bin/s2t-receiver-hub
```

Go 后端使用标准库实现同一套协议、状态文件和跨语言 flock，管理器只接受当前用户拥有、非符号
链接、组/其他不可写的本地二进制并检查 `version` 输出（backend=go, protocol=2）。设置
`backend = "go"` 后按需启动 Go Hub；二进制缺失、架构不符、版本不兼容时报告原因并恢复经验证
的 Python 实例（`fallback_to_python=true`），显式切换失败时返回 `recovered=true,
active_backend="python"`，不重放正文。旧配置与手动管理的实例（`managed=false`）不会自动停止。
Python/Go 黑盒对照由 `tests/integration/hub_contract.py` 对同一组协议向量分别运行；Go 并发
测试使用 `go test -race ./...`。

## 手动兼容入口

```sh
# 渲染 0600 状态文件与插件目录（默认 stdpath("data")/s2t/）
python3 lua/s2t/output/claude_receiver_hub.py setup
# 手动启动本机 loopback Hub（前台运行；生产不要加 --test-faults）
python3 lua/s2t/output/claude_receiver_hub.py serve \
  --state-file "$HOME/.local/share/nvim/s2t/claude-receiver.json"
# 在 cmux 内启动目标会话并加载渲染后的插件
claude --plugin-dir "$HOME/.local/share/nvim/s2t/claude-receiver-plugin"
```

旧版 v1 状态/客户端需显式 `compatibility = "legacy"` 且 Hub 加 `--legacy-compat`；认证失败
不会自动降级。手动 Hub 的元数据 `managed=false`，管理器不会自动停止或接管。

## 验证命令

```sh
# 全部离线单元/集成/黑盒/安装契约/Go race 套件（失败返回非零）
nvim --headless -u tests/minimal_init.lua -l tests/run.lua

# 协议黑盒对照（Python 与 Go 同一组向量）
python3 tests/integration/hub_contract.py

# 渲染后 receiver.js 的 Node 协议测试（签名线缆、长轮询、退避恢复、超时释放、not_in_cmux）
python3 tests/integration/plugin_js.py

# 用户级安装契约（可加 --skip-real 跳过真实 Claude TUI；真实 TUI 需要 claude/tmux 与
# 可用的 ANTHROPIC_BASE_URL/ANTHROPIC_API_KEY，运行在隔离 CLAUDE_CONFIG_DIR 与临时目录）
python3 tests/e2e/claude_install.py
python3 tests/e2e/claude_install.py --skip-real

# Go 并发/竞态测试
(cd receiver && go test -race ./...)

# 基准测量（示例参数；完整方法见 docs/claude-receiver-performance.md）
python3 tests/bench/receiver.py --backend python --protocol v2 \
  --sessions 0 1 10 --warmup-s 5 --duration-s 30 --deliveries 100
```

真机 cmux 测试使用专用测试工作区、隔离配置与唯一普通文本标记，先核对 PID/窗口再投递；模拟
进程/Node 夹具只提供负载与协议验证，不能替代 hook 加载、进程归属与实际输入框变化（真实
Claude TUI 的 hook 注册与草稿填入由 `claude_install.py` 单独实测）。

## Codex 不受支持 / 已放弃（0.179.0 真机复测，附历史版本）

证据文件：`tests/e2e/codex.md`（隔离环境、复现步骤、原始观测与按版本结论）。

| 核对项 | 证据与结论 |
|---|---|
| 身份 | 隔离 `CODEX_HOME` 真实 TUI 通过共享 app-server 加载线程；`thread/loaded/list` 只有线程 ID，无 Surface/TUI 当前视图映射；TUI 退出后仍返回已加载 ID。本插件仍以实时进程 `pid:<pid>` + 进程启动标识 + `CMUX_SURFACE_ID` 映射候选，线程切换不会改变 PID。 |
| `codex queue`（CLI / app-server） | 0.179.0：`codex queue --message` 正文出现在 `ps` argv（违反 R7）；只返回 `Queued message <id>` 无完成回执；composer 有草稿时新轮次仍自动开始并完成（0.177.4 历史记录为同一行为）。`thread/queue/add` 在草稿保留时 1 秒内自动开新轮次。 |
| 共享 app-server / `--remote` | 真实 TUI（`--remote unix://...`）能收到并显示外部 `turn/start` 与 `thread/queue/add` 触发的轮次，证明同一服务共享线程事件；但外部请求不检查草稿/忙碌且无法回读 composer。同 PID 切换线程后向旧线程投递仅在旧线程执行，当前 TUI 视图不显示（错投风险）。 |
| 插件/扩展与 hooks | hooks 有 `SessionStart`（仅启动一次）、`UserPromptSubmit`（含正文，按 R7 不得写日志）、`Stop`；新建/切换线程无 `SessionStart`，不能证明当前线程持续绑定。无 composer 读取/填入/提交接口。 |
| app-server 协议面 | 0.179.0 schema 的 `ClientRequest` 无任何 draft/composer 读写方法（0.160.0 共 167 方法，同样为零）；只有 `turn/*`、`thread/queue/*`、`thread/inject_items` 等线程级操作。 |
| statusline provider | 只读 MCP statusline，不能读写 composer 或注入消息。 |
| 当前判定 | 支持已放弃：填入、完整提交、仅发送全部不实现、不开放；只交付诊断与明确拒绝原因，保持原有拒绝行为。 |

## 定位与预览边界

- cmux 2.x 使用 `cmux --json identify` 定位调用者，`cmux --json session current snapshot`
  解析工作区/Screen/Pane/Tab/Terminal 拓扑；`session snapshot` 的 `focused` 字段在
  nightly 中可能滞后，窗口/工作区/聚焦窗格以 `cmux --json window list` 为准（无窗口列表时回退
  `cmux --json workspace list` 的 `focused` 字段）。真实检查必须在 cmux 终端内运行。
- `cmux --json action run triggerFlash --target <pane_id>` 对可见目标触发闪烁；不执行任何
  focus/select 命令。
- cmux 2.x CLI 无 agent message 命令；`cmux send`/`terminal send` 字面 `\n` 转 CR，禁止用于
  投递；标题、屏幕文字、进程名与健康状态不能替代写入瞬间校验。
- 插件只执行结构化 `session current snapshot`/`identify`/`window list`（回退
  `workspace list`）读取与 `action run triggerFlash`，没有 focus/select 命令；隐藏、拓扑读取失败、
  重复短编号、目标移走或身份变化均显式标明且不会隐式重绑。

## 历史真机记录

`docs/acceptance/20261217-011917/report.md` 记录 Claude Code 2.1.348 下 V1–V10 通过（V1 音频为
合成 TTS 回环，非人工口述）、Codex 0.177.4 全阻塞，以及清理与限制；`docs/acceptance/20261216-225749/`
为首轮 U1/离线验证证据。本轮新增的协议/生命周期/性能证据见
`docs/acceptance/claude-receiver-performance.md` 与测试目录；多端接收端 Hub 的逐端证据见
`docs/acceptance/multi-agent-receiver.md`，Codex 0.179.0 U1 真机复测见 `tests/e2e/codex.md`（支持已放弃）。
