# Codex receiver capability evidence (U1)

状态：**本插件已放弃 Codex 支持**。Codex 不是受支持的投递目标；该适配器仅保留诊断与明确
拒绝，不实现填入、提交或仅发送。以下为放弃决定所依据的真机证据。

本文件记录按 `docs/plans/2026-12-19-0015-feat-multi-agent-receiver-hub-plan.md`
KTD3 / U1 对 Codex CLI 的真实终端验证。全部测试在隔离 `CODEX_HOME`、隔离工作目录和
专用的 `codex app-server` unix socket 中进行，只使用虚构标记文本；验证结束后删除临时目录
（含临时复制的登录态）并停止所有测试进程。

## 环境与版本

| 项 | 值 |
|---|---|
| 日期 | 2026-12-19 |
| 平台 | macOS Darwin 24.6.0 (arm64) |
| Codex CLI（主测） | `codex-cli 0.179.0`（`/Users/pittcat/.nvm/versions/node/v24.22.1/bin/codex`） |
| Codex CLI（历史对照） | `codex-cli 0.160.0`（`/Users/pittcat/.bun/bin/codex`，仅命令/协议 schema 核对） |
| 历史记录 | `0.177.4` 的 TUI 行为沿用 `docs/cmux-compatibility.md` 与 V1–V10 报告，本轮未重跑 |
| 隔离方式 | `CODEX_HOME=$(mktemp -d)`、独立 `config.toml`、独立 tmux socket、`--remote unix://<tmp>/app.sock` |
| Hub 模型调用 | 仅短文本 `reply with OK only` 的真实轮次；未使用用户项目或生产会话 |

## 复现步骤（0.179.0）

1. 隔离目录写入最小配置 `approval_policy = "never"`、`sandbox_mode = "read-only"`、
   `model = "gpt-6.3-astra"`、`hooks.json`（`SessionStart`/`UserPromptSubmit`/`Stop`
   只写事件名与脱敏字段到临时文件；不写 `prompt` 内容），复制临时登录态后设 `0600`。
2. 在专用 tmux socket 启动真实 app-server：
   `CODEX_HOME=<tmp>/home codex app-server --listen unix://<tmp>/app.sock`。
   `app.sock` 为 WebSocket（发送 HTTP Upgrade 得到 `101 Switching Protocols`）。
3. 启动真实 TUI 连接同一服务：
   `CODEX_HOME=<tmp>/home codex --remote unix://<tmp>/app.sock --no-alt-screen --dangerously-bypass-hook-trust -a never -s read-only`。
   通过 tmux `send-keys` 输入文本，`capture-pane` 读取界面；经 WebSocket 发送
   `initialize` / `initialized` / `thread/loaded/list` / `thread/read` / `turn/start` /
   `thread/queue/add` / `thread/queue/start`。

## 观测结果

### 1. 共享线程事件可见，但外部请求不检查 composer 草稿

- TUI 启动后 `thread/loaded/list` 返回当前加载线程
  `01a289fa-2fad-7b60-8471-864b5532cfea`，说明 TUI 本身通过同一 app-server 服务
  管理线程。
- 在 TUI composer 中输入草稿 `S2T-DRAFT-KEEP-4827`（不按 Enter），`capture-pane`
  确认草稿显示在输入框。
- 从 WebSocket 客户端发送 `turn/start`（`input` 为 `S2T-WS-TURN-5913 reply with OK only`），
  服务返回 `turn` 且 `status=inProgress`；约 2 秒后 TUI 收到并显示：
  `› S2T-WS-TURN-5913 reply with OK only` / `• OK`，同时 `› S2T-DRAFT-KEEP-4827`
  草稿原样保留在 composer 中。
- 结论：同服务连接确实能把外部轮次事件带入原 TUI 窗口，但**没有读取/检查 composer 草稿
  或忙碌/审批状态的接口**；外部 `turn/start` 会直接开始新轮次，违反 R4（已有草稿时拒绝写入），
  也印证 R5 对“无法检查草稿，可能直接开始新轮次”的风险描述。

### 2. `thread/queue/add` 与 `codex queue` 同样无草稿保护，且正文进入进程参数

- 在草稿仍在 composer 时经 WebSocket 调用 `thread/queue/add`（`clientUserMessageId=s2t-q1`，
  `input.text="S2T-QUEUE-MSG-7311 reply OK only"`），返回 `queuedSubmission.id`；约 1 秒内
  TUI 自动开始并完成了新轮次，显示 `• OK` 和 `Worked for 1s`，草稿仍在 composer 中。
  随后 `thread/queue/list` 已为空，`thread/queue/start` 返回 `-32600 queue is empty`。
- 真实 CLI：`codex queue --remote unix://<tmp>/app.sock --thread <tid> --message
  "S2T-CLI-QUEUE-SECRET-9042 reply OK only"` 退出码 0，stdout 仅为
  `Queued message 01a289fc-... for thread 01a289fa-...`；TUI 自动执行该轮次并显示回复。
  仅返回排队编号，不提供与本目标/动作关联的完成回执（不能用退出码替代用户消息事件）。
- 同一命令运行期间，`ps -axww -o args=` 捕获到完整进程参数：
  `node .../codex queue --remote unix://... --thread ... --message S2T-CLI-QUEUE-SECRET-9042 reply OK only`。
  正文进入进程 argv，违反 R7（正文/凭据不得进入进程参数），因此即使只考虑仅发送通道也
  必须排除 `codex queue`。
- 草稿保留但新轮次已开始：不构成“仅填入”，也不能作为安全提交；失败后自动转入仅发送
  同样违反 R4/R5。

### 3. 协议面没有 composer / draft 能力

对 `codex app-server generate-json-schema --experimental` 生成的
`ClientRequest.json` / `ServerNotification.json` 检索：
- 0.179.0 请求方法中存在 `turn/start`、`turn/steer`、`turn/interrupt`、
  `thread/queue/{add,list,start,update,delete,reorder}`、`thread/inject_items` 等线程/轮次方法。
- 没有任何方法名或参数包含 `draft` / `composer` 读写/填入/提交语义（唯一相关字段是
  app 元数据 `composerIcon`）；服务端也不暴露 TUI 客户端当前正在查看的线程或草稿状态。
- 0.160.0 生成的 `ClientRequest.json` 共 167 个方法，同样没有 `draft`/`composer` 方法。

### 4. hooks 只能给事件线索，不能提供持续绑定

- `SessionStart` 在 TUI 启动时触发一次，载荷含 `session_id`、
  `transcript_path`、`cwd` 等。
- 对正常提交、外部 `turn/start` 和 `thread/queue/add` 触发的轮次，`UserPromptSubmit`
  触发并带 `session_id`、`turn_id`、`prompt`（正文在 hook 载荷中，按 R7 不得写入日志），
  `Stop` 在轮次结束时携带同一 `turn_id` 与最后回复。
- 用 TUI Agents 选择器在同一进程内新建线程（PID 不变）后，`thread/loaded/list`
  同时返回两个线程 ID，但未出现新的 `SessionStart`；hooks 与协议都没有“当前 TUI 正在显示
  哪个线程”的持续查询。故单次启动通知或仅凭 PID/最近活跃/名称不能证明持续绑定（KTD3）。

### 5. 同 PID 切换线程后的错投与退出残留

- 同一 TUI 进程（PID 63423 不变）从 Agents 选择器新建第二个线程
  `01a289fc-f168-7701-9ba6-d0b6ccad7592` 后，`thread/loaded/list` 返回旧线程
  `01a289fa-2fad-7b60-8471-864b5532cfea` 与新线程两个 ID。
- 此时向旧线程发送 `thread/queue/add`（`S2T-OLD-THREAD-8821 reply OK only`），
  服务在旧线程上执行了轮次（hooks 记录 `session_id=旧线程` 的
  `UserPromptSubmit`/`Stop`），而当前 TUI 视图（新线程）中没有出现该消息。
  说明选择后线程切换会让旧目标在 PID 未变时把正文投递到用户当前看不到的旧线程，
  不满足 R2/R4 的身份冻结与失效要求。
- 退出 TUI 后进程消失，但 app-server 的 `thread/loaded/list` 仍返回两个线程 ID；
  加载线程列表不能作为“仍有 TUI 窗口在接收”的证据，旧目标只能依赖进程退出/身份校验失效。

## 按版本结论

| 版本 | 线程来源/正文通路证据 | 原窗口事件 | 草稿接口 | 回执 | 结论 |
|---|---|---|---|---|---|
| 0.160.0 | `queue --message` 在 argv；`app-server`/`--remote` 存在；schema 无 composer 方法（167 方法） | 未在本轮重跑 TUI | 无接口 | 仅排队编号 | 仅诊断；不支持（支持已放弃） |
| 0.177.4 | 历史记录：`codex queue` 在已有草稿时直接开启新轮次且无动作完成回执 | 历史报告未证明可控 | 无接口 | 无匹配完成事件 | 仅诊断；不支持（沿用历史证据） |
| 0.179.0 | 真实隔离 TUI：`turn/start` / `thread/queue/add` 共享线程并在原窗口显示；`codex queue` 正文进 argv；无 composer 方法 | 外部轮次能在原窗口显示，但需新轮次且绕过草稿 | 无读取/填入接口 | `codex queue` 仅排队编号；只能靠事件线索，非每动作确认 | 仅诊断；不支持（支持已放弃） |

## 决策表落点（KTD3 / U5）

- **填入**：无 composer 读取/填入/回读接口 -> 不开放。
- **完整提交**：无法检查草稿/忙碌/排队/审批，无当前线程持续身份与匹配完成回执；
  `codex queue` 还违反 R7 -> 不开放。
- **仅发送**：不实现也不开放；用户已决定放弃 Codex 支持，不计划仅发送模式。
- **其余**：保留进入确认框后复制/重选/本地粘贴能力；`:S2TDoctor` 与适配器明确说明不支持原因，
  不把模拟夹具或静态分析计为真机通过。
