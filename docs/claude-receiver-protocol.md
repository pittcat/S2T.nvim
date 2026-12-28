# S2T 接收端协议（Protocol v2；Claude + Go 多端扩展）

本文件冻结 Lua 控制端、Claude Code 会话接收插件、Pi/OMP 接收扩展与本地 Hub（Python / Go
两种后端）之间的线协议、认证、生命周期和错误语义。行为回归以
`tests/integration/hub_contract.py`（Python 与 Go 共用 Claude 样本；Go 额外跑多端向量）和
`tests/integration/plugin_js.py` 为准。Python 后端保持 Claude-only；多端能力仅由 Go Hub
通过 `multi_agent_v1` 能力声明开放（见第 6 节）。

## 1. 范围与身份

- 只监听 `127.0.0.1`，不提供远程服务。
- 状态文件默认 `stdpath("data")/s2t/claude-receiver.json`，也可通过
  `output.cmux.claude_receiver.state_file` 指定。目录 `0700`、文件 `0600`；读取时会检查
  非符号链接、属主为当前用户且组/其他用户无权限，否则拒绝启动并报告
  `insecure_state_file` / `insecure_state_directory`。
- 状态文件字段：

| 字段 | 说明 |
|---|---|
| `protocol` | 固定 `2` |
| `instance_id` | 安装实例标识（健康挑战校验使用） |
| `port` / `url` | 回环监听端口与地址 |
| `bootstrap_token` | 插件注册凭据；仅渲染进安装/手动插件副本 |
| `control_token` | 控制端凭据；只存在于 `0600` 状态文件，不进入插件副本/日志/进程参数 |
| `hub_version` / `plugin_template_version` | 诊断与升级追踪 |
| `claude_sessions_dir` | Claude Code 会话登记目录（默认 `~/.claude/sessions`，隔离测试可覆盖） |
| `server_wait_max_ms` | 服务端单次长轮询等待上限（默认 `15000`） |
| `session_expiry_ms` | 会话空闲过期时间（默认 `30000`，须大于客户端截止时间） |
| `credential_ttl_ms` | 短期会话凭据有效期（默认 `300000`） |
| `auth_skew_ms` | 请求时间戳允许偏差（默认 `30000`） |
| `cleanup_interval_ms` | 后台清理周期（默认 `1000`） |
| `agent_secrets` | 仅 Go 多端：按 agent 名（`pi`/`omp`）隔离的扩展安装密钥；不出现在健康、状态、日志或进度输出中。由 `s2t-receiver-hub setup-agent --state-file … --agent pi|omp --json` 生成/轮换/移除（`--remove`），保留 Claude 的 bootstrap/control 凭据不变。|

- 运行元数据写入 `<state>.runtime.json`（`0600`），只含 `pid/port/protocol/version/backend/
  instance_id/managed/started_at`，不含凭据。
- 单实例锁：`<state>.init.lock` 串行化状态初始化；`<state>.serve.lock` 由 Hub 进程持有
  （操作系统 `flock`，Python/Go 互通）。竞争启动者等待已启动实例通过挑战校验后就绪，随后
  输出 `ALREADY_RUNNING pid=… port=…` 并以 0 退出；锁被未知进程持有时以 3 退出并报告
  `lock_held`，不会杀进程。端口被占用时以 2 退出并报告 `port_in_use`。
- 会话身份在注册时联合校验：连接客户端 PID（`lsof`）、当前 UID（`ps`）、Claude 会话登记
  文件 `<sessions_dir>/<pid>.json`（`kind=interactive` 且 `sessionId` 匹配）。cmux 读取
  `CMUX_SURFACE_ID` / `CMUX_WORKSPACE_ID`；普通交互式 SSH 终端在显式上报
  `location.type="ssh_tty"` 提示且非 tmux/cmux 身份时进入 Linux `/proc` SSH TTY 校验（见下）。
  其余无 cmux/tmux/SSH 终端返回 `not_in_cmux`（或旧 Hub 对 `ssh_tty` 提示回退 cmux 报 `not_in_cmux`），
  插件停止本会话后续注册重试。长时间等待被唤醒投递正文前再次核验身份。
- **tmux 定位对象**（`location`）：`{"type":"tmux","pane_id":"%3","tmux_session_id":"$1",
  "window_id":"@2","pane_tty":"/dev/pts/3","socket":"/tmp/tmux-1000/default",
  "server_pid":12345,"server_start":"Sat Dec 19 14:25:09 2026"}`。客户端注册时仅上报用于
  定位的 `pane_id/socket/server_pid`（真实 Claude function hook 通过 `$.env.get("TMUX")` /
  `$.env.get("TMUX_PANE")` 读取；extension 通过进程环境读取）；Hub 在注册、`/request` 排队和
  `/poll` 发放正文前重新观测并校验：
  1. socket 为当前用户所有的 socket 文件，不跟随符号链接；server PID 属于当前用户且
     `ps -o lstart=` 启动标识与绑定一致（跨代重启拒绝；观测方统一强制 C locale，避免
     不同 `LANG`/`LC_*` 产生本地化日期格式导致身份不匹配）。
  2. 经 `tmux -S <socket> display-message/list-panes` 查询 server PID、所有 pane 的 TTY 与
     会话/窗口 ID；agent 进程 TTY 必须唯一匹配一个 pane（多个候选拒绝 `ambiguous_pane`）。
  3. agent 进程必须位于该 pane shell 的进程祖先链内，且属于 pane 的终端前台进程组
     （`ps -o pgid= / tpgid=`）；Shell 接管或后台任务拒绝 `not_foreground`/`ancestry_mismatch`。
  4. 注册记录的 `location` 与 `generation` 绑定到会话；投递目标必须同时匹配 `type=tmux`、
     pane、socket、server PID/启动标识、agent、native session ID 与 generation，跨目标/跨
     pane/跨 agent 返回 `target_mismatch`。旧的 `type=cmux` 客户端与目标路径保持不变。
- **普通 SSH 终端定位对象**（Go Hub 能力 `ssh_tty_v1`，Linux）：客户端仅在无有效 tmux 位置且无
  cmux surface 时，若环境存在 `SSH_TTY` 或 `SSH_CONNECTION` 则上报定位提示
  `{"type":"ssh_tty","tty":"/dev/pts/2"}`（仅 `SSH_CONNECTION` 时 `tty` 可省略；`tty` 只作辅助核验）。
  显式位置优先级为 tmux → cmux → `ssh_tty`；进程位于 tmux/cmux 内或同时观测到 cmux surface 时
  拒绝按裸 TTY 注册，绝不降级已有身份。Hub 用纯 `/proc` 与 `stat`（无外部子进程探测）核验：
  1. 同 UID、进程存活非僵尸、`/proc/<pid>/stat` `tty_nr` 非 0 且与 `/dev/pts/N` 的 `st_rdev` 一致；
     若提示含 `tty` 则规范化后必须与真实控制终端一致。
  2. 会话首进程（session leader）位于进程祖先链且 `tty_nr` 相同，其父进程为当前用户或 root 的
     `sshd` 会话进程且命令行含 `@pts/N`（对应真实 TTY，非 `@notty`）；会话 shell `environ` 可读时
     还需含 `SSH_CONNECTION`/`SSH_TTY` 等 SSH 登录证据并与 TTY 一致；祖先链不得含 tmux/cmux。
  3. 注册时要求终端前台进程组（`tpgid == pgid`）且非停止态；后台/停止拒绝 `not_foreground`。
  4. 核验通过后 `location` 仅含
     `{"type":"ssh_tty","tty":"/dev/pts/2","location_id":"<24hex>"}`：不含 `pane_id`/`surface_id`/`socket`，
     也不泄露原始 PID/设备号。`location_id` 由 Go 对 TTY 路径、`st_rdev`、PTY `st_ino`、会话首进程与
     Agent 的 `starttime` 等派生：同一进程与终端生命周期跨重注册稳定（`sameIdentity` 保留代次），
     进程替换、PTY 断开重建（inode 变化）或登录会话变化都会改变 `location_id`。
  5. 投递匹配要求 `location.type == "ssh_tty"`、`location_id` 与 `tty` 一致、`session_id`/`agent` 一致
     且 `generation` 非空精确相等（含 Claude），绝不按 TTY 字符串单独匹配。已注册后若进程暂时退到
     后台（`live=true`、`foreground=false`）或短暂无法观测（`observable=false`），Hub 保留会话与代次、
     暂停领取/排队正文（`/request` 返回 `failed, definite=true` 的 `not_foreground` / `identity_unobservable`），
     恢复前台后仍只发给同一身份；进程消失、PTY inode 复用或登录断开则判定身份失效并移除旧记录。
     `/status` 对 `ssh_tty` 会话返回 `live` 与 `foreground`。

## 2. 请求认证（无长期密钥明文）

每个有认证要求的请求携带以下请求头：

```
X-S2T-Protocol: 2
X-S2T-Role: control | bootstrap | session
X-S2T-Nonce: <8..128 位 [A-Za-z0-9_-]>
X-S2T-Ts: <Unix 毫秒时间戳>
X-S2T-Mac: <HMAC-SHA256 小写十六进制>
X-S2T-Key: <session 角色必填，注册返回的 key_id>
```

签名原文（UTF-8，`\n` 连接）：

```
s2t-receiver-v2
<METHOD>
<PATH>
<ROLE>
<NONCE>
<TS>
<sha256hex(原始请求体字节)>
```

- `control` 角色密钥为 `control_token`；`bootstrap` 角色密钥为 `bootstrap_token`；
  `session` 角色密钥为注册下发的短期 `session_secret`（`X-S2T-Key` 仅用于定位记录）。
- 服务端校验协议版本、角色、时间戳偏差、HMAC、nonce 重放缓存（保留 `2 × auth_skew_ms`）与
  会话凭据有效期。
- 错误码：`auth_required`、`invalid_role`、`invalid_auth`、`auth_expired`、`replay_detected`、
  `control_auth_failed`、`bootstrap_auth_failed`、`session_auth_failed`、`unknown_session`、
  `session_expired`、`session_closed`（HTTP 401）。
- 角色 `agent`（仅 Go `/agents/register`）：请求头额外带 `X-S2T-Agent: pi|omp`，签名密钥取
  `agent_secrets[agent]`；错误码 `invalid_agent`、`agent_not_configured`、`agent_auth_failed`、
  `agent_disabled`。Claude 的 `bootstrap_token` 不能用于该角色，Pi/OMP 的密钥也不能用于
  Claude `/register` 或 control 角色；nonce 重放缓存按 `agent:<name>` 分域。

### 2.1 服务身份证明

- 健康检查：`GET /health?challenge=<8..128 位随机值>` 返回 `challenge` 与
  `proof = hex(HMAC-SHA256(control_token, "s2t-health-v2\n" + challenge))`。无 challenge 时只返回
  版本/能力/实例元数据，不返回密钥。非法 challenge 返回 400 `invalid_challenge`。
- 同连接服务端证明（Lua 控制端发送正文前强制）：控制端发起 `POST /request` 时带
  `Expect: 100-continue` 与 `X-S2T-Challenge`，先只发送请求头；服务端在 `100 Continue`
  响应头中返回 `X-S2T-Proof = hex(HMAC-SHA256(control_token, "s2t-conn-v2\n" + challenge))`；
  控制端校验通过后才写入含正文的请求体。若健康检查后端口易主，替代进程无法给出证明，连接
  在正文写入前关闭并返回明确失败 `server_proof_failed`（`definite=true`），拿到不正文或长期密钥。

## 3. 接口

所有响应为 `application/json; charset=utf-8`，带 `X-S2T-Protocol: 2`，默认 `Connection: close`。

### GET /health

- 200：`ok, service="s2t-claude-receiver", protocol, version, backend, instance_id, pid, port,
  managed, draining, capabilities, template_version, agent_extension_version`；带 challenge 时
  附加 `challenge, proof`。
- `capabilities`：Python 与旧 Hub 为 `signed_auth, long_poll, drain, challenge`；当前 Python/Go
  均声明 `tmux_v1`（tmux 目标位置校验）；Go 额外声明 `multi_agent_v1`，且在支持 `/proc` 终端核验的
  Linux Go Hub 上声明 `ssh_tty_v1`（普通 SSH TTY 位置核验与投递授权；Python Hub 不声明也不支持
  `ssh_tty`）。缺少 `multi_agent_v1`
  的 Hub 不合并 Pi/OMP 目标，缺少 `tmux_v1` 的端点在 Lua 就绪检查中显示升级提示并阻止 tmux
  投递；Python 后端不支持 Pi/OMP（`/agents/register` 明确返回 HTTP 403
  `agent_backend_unsupported`）。`/status` 顶层同样返回 `capabilities`。
- 400 `invalid_challenge`。

### POST /register（bootstrap）

- 请求体：`protocol_version`（当前 `"2"`）、`template_version`（当前 Claude 插件模板版本，
  本文档对应 `0.5.0`，仅诊断元数据）、`capabilities`（`{fill?, submit?}` 运行时探测声明），以及可选
  `location`（tmux 或 `ssh_tty` 定位提示，见第 1 节；缺失时走旧 cmux 环境校验）。签名覆盖该 JSON 原始字节。
- 成功 200：`ok, protocol, agent, generation, key_id, session_secret,
  credential_expires_at_ms, server_wait_max_ms, session_expires_ms, location, actions,
  capability_reason`。
- 同一存活且身份未变（pid/session_id/surface_id/workspace_id 相同且存活校验通过）的会话再次
  注册视为短期凭据刷新：保留在途 pending，追加新的 key 别名；身份变化或旧记录失效则旧记录
  移除，其在途请求按未知结果结算。
- 错误：403 `not_in_cmux`（无 cmux 环境、无有效 tmux 且未通过 `ssh_tty` 校验）、403 `identity_unavailable`、
  403 `ssh_tty_unsupported`（非 Linux 等不支持平台）；未知非空 `location.type` 返回 `invalid_location`；
  `ssh_tty` 失败还可返回 403 `ssh_login_unavailable`、`location_mismatch`、`identity_mismatch`、`not_foreground`；
  tmux 校验失败：403 `invalid_location`、`invalid_socket`/`socket_missing`/`socket_insecure`/
  `socket_not_owned`、`server_unavailable`/`server_unobservable`/`server_mismatch`/
  `identity_changed`、`tty_unobservable`、`pane_not_found`/`pane_mismatch`/`ambiguous_pane`、
  `ancestry_mismatch`/`not_foreground`、`tmux_unavailable`、`location_mismatch`。
- Claude 会话能力：仅当 `protocol_version` 匹配时，`actions` 取服务端支持动作与注册声明
  `capabilities` 的交集；`template_version` 仅作为诊断元数据记录，不参与版本允许列表。
  缺字段、协议不匹配或未声明动作仍可注册为诊断会话，但 `actions=[]` 且带 `capability_reason`
  （`protocol_version_unverified` / `no_verified_declared_action`）。旧 Hub 可能返回
  `plugin_version_unverified`，Lua 保留对应提示。Hub 与 Lua 双方拒绝禁用动作。
- 会话增加 `generation`（注册代次，替换/重注册时递增；同身份刷新保留）和进程启动标识绑定
  （连接进程的 `ps -o lstart=`，统一强制 C locale；PID 复用会因启动标识不同而被视为新会话并移除旧记录）。

### POST /agents/register（Go；角色 `agent`）

- 请求头：签名头 + `X-S2T-Role: agent` + `X-S2T-Agent: pi|omp`；只用该 agent 的
  `agent_secrets` 校验。HTTP 400 `invalid_agent`；403 `agent_not_configured`/`agent_disabled`/
  `not_in_cmux`/`identity_unavailable`；401 `agent_auth_failed`/`invalid_role`/`auth_expired`/
  `replay_detected`。
- 请求体：`session_id`（扩展在当前原生上下文读到的会话 ID）、`instance_id`（每次扩展加载
 实例随机值；重载/切换变化）、`protocol_version`（当前 `"2"`）、`client_version`
  （仅诊断元数据）、`extension_version`（当前 `1.3.0`，仅诊断元数据）、`capabilities`
  （`{fill?, submit?}` 声明），可选 `location`（tmux 或 `ssh_tty` 定位提示；tmux 一旦提供则走 tmux 校验并忽略
  cmux surface 字段，`ssh_tty` 在无 cmux surface 时走第 1 节 Linux `/proc` 校验），以及可选的 `surface_id` / `workspace_id`（cmux 模式下扩展从自身环境
  读取的 `CMUX_SURFACE_ID` / `CMUX_WORKSPACE_ID`）。字段缺失/空返回 400 `invalid_request`；
  身份字段含空白/控制字符或超过 128 字节返回 400 `invalid_request`。
- 身份：连接客户端 PID 用 `lsof` 定位并沿进程祖先匹配 `pi`/`omp` 进程命令名，校验当前 UID、
  进程启动标识 `lstart`。服务端优先用 `ps` 观测进程环境中的 `CMUX_SURFACE_ID` /
  `CMUX_WORKSPACE_ID`；Pi/OMP 改写进程标题后原环境可能不可见，此时接受经签名通道上报的
  `surface_id`/`workspace_id`（两者都必须非空，若 `ps` 观测到环境则必须一致，否则 403
  `identity_mismatch`；缺失返回 403 `not_in_cmux`）。服务端把连接 PID、启动标识、UID、
  cmux 工作区/Surface、agent 名、客户端声明的原生会话 ID、`instance_id` 与注册代次绑定到新凭据；
  全量复核时若注册时曾观测到环境，后续必须仍可观测且一致。扩展属于同用户可信代码；进程检查
  不能隔离同进程恶意代码，因此扩展在写入前还会复核当前会话上下文。
- 能力交集（KTD5）：`protocol_version` 必须匹配当前 Hub 支持值；协议变更代表机制不兼容，
  需同步提升协议版本。`capabilities` 由扩展按当前客户端实际接口探测声明（不是按客户端版本号
  猜测），`actions` 取“服务端支持动作 ∩ 注册声明动作”。`client_version`、`extension_version`
  只记录用于诊断，不参与允许列表；仅升级扩展/客户端版本不会让已有会话失效。协议不匹配或未声明
  可用动作时仍可注册为诊断会话，但 `actions=[]` 且带 `capability_reason`
  （`protocol_version_unverified` / `no_verified_declared_action`）；旧 Hub 可能返回
  `extension_version_unverified`，Lua 保留对应提示。Hub 与 Lua 双方拒绝禁用动作。
- 相同 PID、相同 agent、相同 `instance_id`、相同原生会话 ID、Surface/Workspace/启动标识且存活
  的重注册视为短期凭据刷新：保留 `generation` 与在途 pending，追加 key 别名，更新密钥/能力声明。
  `instance_id`、`session_id`、Surface/Workspace 或启动标识任一变化（切换、重载、退出后复用 PID）
  都会使旧记录失效、移除旧 key、旧代次请求按 R6 结算（未投递 `session_replaced` 明确失败；已投递
  `receipt_lost` 结果未知），并分配新的单调递增 `generation`。
- 成功 200：`ok, protocol, agent, generation, instance_id, location, actions,
  capability_reason, key_id, session_secret, credential_expires_at_ms, server_wait_max_ms,
  session_expires_ms`。tmux 模式使用第 1 节的 pane/前台进程组/祖先/代次校验；`/request`、
  `/poll` 发放正文前全量重验，`/status` 返回每个会话的 `location`、`generation`、
  `surface_id`（tmux 时为空串）等字段供 Lua 就绪与确认窗展示。
- Lua `:S2TTarget` 首次使用时会对比已安装扩展/插件模板并自动刷新自有副本（不覆盖非自有目录、
  不自动安装缺失扩展）；已加载旧副本的客户端会话需重启后才会以新模板重新注册。

### POST /poll（session）

- 请求体 `{"wait_ms": <int>}`，可省略（旧客户端省略时立即返回，等价 `0`）。`wait_ms` 被钳制到
  `server_wait_max_ms`。
- 每会话至多一个等待请求；等待中的会话再次 `/poll` 返回 409 `poll_in_progress`。
- 有未投递 pending 时立即交付一次：`{"ok":true,"next":{"request_id","target_version","action",
  "text","session_id","generation"}}`，随后清除服务端保存的正文；重复轮询返回 `next:null`。
  `session_id`/`generation` 供 Pi/OMP 扩展在写入前核对当前上下文与注册代次；旧 Claude 插件忽略
  这两个新增字段。
- 长轮询等待期间会话被注销、被新 `instance_id`/会话 ID 替换或 PID 启动标识变化时，等待者被唤醒并
  收到 401（旧 key 已删除），不会得到正文。
- `wait_ms > 0` 且无 pending 时在会话条件变量上等待（释放共享锁），任务到达立即唤醒被选中的
  会话；等待超时返回 `{"ok":true,"next":null}`；会话关闭/过期/身份失效返回 401；
  断开/停止时释放等待状态。等待期间销毁会话记录会通知等待者并清理其 pending。
- 服务端等待上限 `<` 客户端请求等待与 HTTP 截止时间 `<` 会话空闲过期时间；默认值为
  服务端 `15000ms`、插件等待 `12000ms`、插件 HTTP 超时 `18000ms`、会话过期 `30000ms`。
  插件注册时使用服务端返回的 `server_wait_max_ms` 推导等待时间并在超时后等待底层请求结束，
  避免悬挂请求累积；连接失败指数退避（150ms 起、上限 5s、±20% 抖动），恢复后自动重新注册。

### POST /result（session）

- 请求体：`request_id, target_version, action, ok, status, definite, code?, message?`（不回传正文）。
- 仅接受当前会话当前已投递请求的回执；无 pending 返回 200 `{"ok":false,"error":"no_pending_request"}`，
  未投递返回 `request_not_delivered`，重复/迟到回执返回 `{"ok":true,"ignored":true,
  "reason":"duplicate_result"}`，字段不匹配返回 400 `request_mismatch`。错误会话令牌不能完成其他
  请求，迟到或重复回执不能完成后续请求。
- 测试故障注入 `/control/fault`（仅 `--test-faults`）可丢弃下一次回执以验证未知结果路径。

### POST /request（control；支持同连接 100 Continue 证明）

- 请求体：`request_id, target_version(任意 JSON 标量), action("fill"|"submit"), text,
  target{session_id, surface_id, workspace_id, agent?, generation?}, timeout_ms?`。
- 校验：缺少必填字段/空文本/非法动作 -> 400 `invalid_request`。
- 路由匹配：`session_id` + `surface_id`（不匹配返回 `target_mismatch`）+ `workspace_id`；
  `agent`（存在时必须匹配会话 agent）与 `generation`（存在时必须等于会话注册代次）；
  非 Claude 会话必须提供 `generation`，缺失/过期/类型不匹配均返回 `target_mismatch`
  （失败且 `definite=true`）。无存活匹配返回 200 `target_unavailable`。
- 动作权限：`action` 不在会话 `actions` 交集内 -> 200 `failed, definite=true,
  code="unsupported_action"`，不排队、不投递；Lua 在发送前也做同样检查。
- 幂等：以 `request_id` 记录请求指纹（target 字段、target_version、action、text 的 SHA-256）；
  重复请求若指纹相同，等待同一 pending 或直接返回原始终态结果（成功/失败/受理/未知/超时），
  绝不重新排队或再次投递；相同 `request_id` 不同指纹返回 400 `request_id_conflict`；文本不保存在
  记录中。记录在 pending 清理后保留至少 10 分钟，janitor 回收过期记录。
- 同目标已有 pending（不同 `request_id`）返回 `in_flight`（`definite=false`）；Hub 正在 drain
  返回 `hub_draining`（`definite=true`）；目标已有存活等待者时只唤醒该会话。
- 等待回执至多 `timeout_ms`（钳制 100..60000，默认 4000）：
  - 正文未投递即超时：`status="failed", definite=true, code="target_timeout"`；
  - 已投递后超时/丢回执：`status="unknown", definite=false, code="receipt_lost"`。
- 控制连接在正文未投递前断开会取消待投递项；切换/停止期间禁止新投递。drain 关闭前等待在途
  控制响应写完再退出，避免客户端收到无响应断连。

### POST /status（control）

- 返回 `ok, service, protocol, version, backend, instance_id, managed, draining, pid, port,
  server_wait_max_ms, session_expiry_ms, sessions[]`。
- 每会话字段：`pid, session_id, surface_id, workspace_id, name, agent, generation, actions,
  client_version, extension_version, protocol_version, capability_reason, live, registered_at, updated_at,
  last_poll_age_ms, waiting, pending_request_id, pending_action, pending_delivered`。
  不包含凭据、启动标识或正文。旧客户端可忽略新增字段。
- `POST /control/revoke_agent`（control）：`{"agent":"pi|omp","disable":true?}` 立即撤销该
  agent 的全部存活会话：未投递 pending 明确失败 `code="agent_revoked"`，已投递 pending 结算为
  `unknown/receipt_lost`，旧凭据失效；默认 `disable=true` 使其后续注册返回 403
  `agent_disabled`。其他 agent 不受影响。
- `POST /control/enable_agent`（control）：`{"agent":"pi|omp"}` 清除停用标记并从 0600 状态文件
  重新读取 `agent_secrets`（用于 `setup-agent` 轮换/移除后不重启 Hub），返回 `configured`
  表示该 agent 是否仍有安装密钥；不改动 Claude 凭据且不返回任何密钥。

### POST /control/shutdown（control）

- 请求体 `{"drain_ms": <int>}`；立即设置 `draining` 拒绝新 `/request`，等待在途 pending 结算
  （完成回执或到达 drain 上限），随后释放监听与锁并正常退出。仅经控制认证且调用方已核验
  实例管理标记的自管实例会被管理器停止；手动 `serve` 实例 `managed=false` 不会被自动接管/停止。

### 回执规范化

失败码默认消息表：`busy, draft_present, composer_unavailable, fill_failed, fill_unverified,
submit_error, submit_unverified, submit_dropped, unsupported_action, receipt_lost, target_timeout, in_flight,
hub_draining, identity_invalid, accepted, agent_revoked, request_id_conflict`。
`ok=true` 时 `status` 归并为 `filled`（fill）或 `submitted`（submit）、`definite=true`、
无 `code`；`definite=false` 且非 unknown 时归一为 `unknown`。
**受理单独处理**：会话 `/result` 上报 `status="accepted"`（即使 `ok=true`）时，Hub 归一为
`ok=false, status="accepted", definite=false, code="accepted"`（或保留明确 code）与人工核对提示，
不会变成 `filled`/`submitted` 成功；Lua `dispatch.lua` 将 `accepted` 作为“已受理待核对”状态，
保留正文与目标、不自动重发。

## 4. 生命周期与后端

- 状态机：`Stopped -> Starting -> Ready`（或 `Blocked` 诊断）`-> Draining -> Stopped`。
  首次查目标或已绑定发送前由 `receiver_manager` 按需启动，并发启动在同进程内合并回调，
  跨进程由 Hub 文件锁收敛为单个 PID。状态文件缺失/权限不安全/损坏/旧协议分别报告诊断，
  不覆盖凭据、不杀进程、不自动降级。
- 后端选择：`output.cmux.claude_receiver.backend = "python" | "go"`，默认 `python`；
  `go_binary` 默认 `stdpath("data")/s2t/bin/s2t-receiver-hub`（可用 `scripts/build-receiver-hub.sh`
  构建）。Go 可执行文件需为当前用户拥有的普通可执行文件（拒绝符号链接、组/可写权限），
  `version` 子命令输出 JSON（`backend="go", protocol=2`）。缺失/权限不可信/架构不符/版本不兼容
  时报告原因并按 `fallback_to_python=true` 恢复经验证的 Python 实例；显式切换在 Go 不可用时
  返回 `recovered=true, active_backend="python"`，不重放正文。
- 切换：`receiver_manager.switch_backend` 设置切换中状态使新 `ensure_ready` 返回
  `hub_switching`（明确失败，不发送），对已验证的自管实例发送经认证的 drain/shutdown，
  等待端口/锁释放后再启动目标后端；旧插件会话凭据失效后自动重新注册，旧正文不会重放。
- 旧协议兼容：仅在配置显式设置 `compatibility = "legacy"` 且手动 Hub 以 `--legacy-compat`
  运行时接受旧版请求；严格模式看到旧状态/旧 Hub 返回 `legacy_state` / `legacy_hub`，认证失败
  不触发自动降级。静态校验（`claude plugin validate`）与真实 Claude Code 2.1.352 用户级安装
  hook 注册测试见 `tests/e2e/claude_install.py`。

## 5. 多端扩展与兼容（Go）

- Lua 仅当健康检查/`/status` 的 `capabilities` 含 `multi_agent_v1` 时才合并 Hub 注册的 Pi/OMP
  目标并展示其动作；Python 后端、旧 Go 二进制或回退到 Python 时保持 Claude-only 行为，相关
  能力明确停用并给出原因。
- 注册密钥隔离：状态文件只把 `agent_secrets.omp` 渲染进 OMP 扩展副本，把 `agent_secrets.pi`
  渲染进 Pi 扩展副本；两者都拿不到 `control_token` 或 Claude 的 `bootstrap_token`。扩展副本与
  安装目录权限收紧为目录 `0700`/文件 `0600`，卸载或不符时拒绝覆盖。
- 服务端动作与兼容策略（扩展模板 `1.3.0`，当前协议 `2`）：
  - Pi / OMP 扩展：按实际 `ctx.ui`、编辑器读写、`sendUserMessage`、`isIdle`/`hasPendingMessages`
    探测声明 `fill`/`submit`，与 Hub 支持动作取交集；客户端版本只作诊断，不作为允许列表。
  - Claude 插件：注册时声明 `protocol_version`、`template_version` 与运行时探测的
    `capabilities`；Hub 按协议与能力交集授权，模板版本仅记录诊断。协议缺失或不兼容的旧副本
    不执行动作；仅模板版本变化不撤销动作。
  - 已知不兼容客户端可另设明确原因/降级；不得仅因第三方客户端、插件模板或扩展版本号变化
    禁用已验证扩展，破坏性机制变化通过提升协议版本表达。
 - Codex：支持已放弃，无合格通道；不注册、不开放动作，仅诊断与负例拒绝（见 `tests/e2e/codex.md`）。
- 回退到 Python：停止 Go 自管实例并启动 Python 后，新能力停用，Claude 插件旧入口继续工作；
  `agent_secrets` 留在状态文件中但 Python 忽略，明确诊断多端不可用。

## 5.1 SSH 远端 helper 与生命周期（KTD4–KTD6）

- 固定 SSH 命令启动用户级 helper（`scripts/s2t-remote.py`，远端安装路径
  `~/.local/share/nvim/s2t/bin/s2t-remote.py`），使用 OpenSSH `BatchMode=yes`、
  `StrictHostKeyChecking=yes`、`ConnectTimeout`、`-T`（无 PTY）与按目的端隔离的
  `ControlPath` 连接复用；host 别名只来自受信配置并校验不含选项前缀、空白或控制字符。
- `serve` 只接受 `list / status / verify / preview / deliver / diagnose` 六种操作；消息为换行分隔 JSON，
  单帧上限 65536 字节，超限/非法帧/未知操作直接返回错误并退出。helper 读取本机 `0600`
  私有状态，经健康挑战与同连接证明验证本地回环 Hub（仅绑定 `127.0.0.1`）。只有 `list`（初始发现）
  会按需启动远端 Hub；`status`（目标详情/刷新用的只读操作）、`verify` 与带目标的 `preview` 均只探测
  运行中的 Hub（`probe_hub` + 签名 `POST /status`），绝不隐式启动 Hub。所有响应携带
  `helper_capabilities`（含 `ssh_tty_v1`、`read_only_status_v1`）。`status` 在远端 Hub 不可达时返回
  `hub_online=false, status="offline"` 且省略 `hub` 元数据；带 `target` 时返回 `ready`、`status`
  （`ok`/`offline`/`unregistered`/`identity_stale`/`backgrounded`/`capability_blocked`）、`reason`、`next_step`、
  最新 `actions`（dict）以及仅在完全匹配 `status=="ok"` 时的 `binding`（绝不把替换实例的绑定自动套给旧目标）。
  正文与长期密钥不进入 argv、日志、错误回显或诊断响应。
- `list` 与 `status` 对普通 SSH TTY 候选直接由 Hub 已核验的 `ssh_tty` 会话构建（`source="ssh"`，
  `location` 为上述三键，无 `pane_id`、无 `visible`），远端没有 tmux 二进制/server/socket 或 tmux 拓扑
  失败只限制 tmux 分支（返回 `partial=true, tmux_error=...`），不影响普通 SSH 目标列出。
  `preview` 对 `ssh_tty` 只返回元数据预览（`metadata_only=true, screen_preview=false`），不调用 tmux、
  不闪窗格、不伪造 `visible=false`。旧版 Hub 缺少 `ssh_tty_v1` 时仍可列出 tmux，普通 SSH 目标给出
  `hub_ssh_tty_unsupported` 升级提示；旧版 helper 不支持 `status` 时返回 `unsupported_op`，Neovim 显示需升级。
- 投递边界：发送端先发送不含正文的 `verify` 帧；helper 按位置类型复核（tmux 查 pane/server 代次与 Hub
  会话；`ssh_tty` 直接查 Hub `location_id`/`tty`/`session_id`/`generation`/`live`/`foreground` 与动作，绕过 pane 拓扑）后返回 `ready`（含 `host`、`instance_id`、请求关联 `rid`、
  已核验 `binding`、一次性 `auth_token`）。发送端校验实例/关联/会话/位置/动作并在本地长度
  限制内编码 `deliver` 帧后才标记“正文可能写出”；helper 在同一通道收到 `deliver` 后再次
  复核授权与目标身份，再以 control 角色调用 Hub `/request`。就绪前失败/超时/断线/帧错误为
  明确失败（零投递）；正文帧之后超时、断线、回执关联或内容不匹配一律返回 `unknown`，由
  Lua `dispatch.lua` 锁定该完整目标（来源/主机/server 代次/pane/session/agent/generation），
  禁止自动重投，直到人工核对并编辑正文后显式确认。
- `package` 按目标 OS/架构生成受控包（manifest 列出每个文件 sha256/mode，含对应架构 Go Hub
  二进制、Python hub/插件模板、Pi/OMP 扩展模板、安装脚本与 helper）与 tar.gz 摘要。
- 远端维护经独立 bootstrap 入口（固定内联 Python，经 SSH stdin 分块接收包）：在私有临时目录
  校验归档摘要与安全解包（拒绝绝对路径、`..`、符号链接/硬链接/设备），再由包内 helper 的
  `lifecycle` 子命令执行：
  - `install/update`：校验 manifest 哈希、平台/架构、目标路径所有权（非自有目录/文件拒绝且
    不改动原安装）；暂存切换后运行既有安装器保留 `.s2t-install.json`、`agent_secrets`
    与 `setup-agent --ensure`；校验新 Go 二进制 `version`（协议/模板/扩展版本），任何失败
    恢复上一版本文件与 marker。
  - `doctor`：只读，不启动 Hub、不修改文件；报告系统/架构/Python/tmux、安装 marker 与权限、
    Hub 二进制版本、状态文件权限与健康检查、Claude/Pi/OMP 安装状态与是否需重启客户端。
  - `uninstall`：仅当没有其他自有客户端时先停止受管 Hub 并撤销授权，只用包内 Hub 卸载自有
    Claude 插件/marketplace，移除自有 Pi/OMP 扩展目录（校验所有权 marker）、固定 bin 目标与
    私有包目录，保留状态文件、凭据与其他客户端文件。

## 6. 错误分类速查

| 场景 | 阶段 | 结果 |
|---|---|---|
| 未投递超时 | 等待会话领取前 | `failed, definite=true, target_timeout` |
| 已投递无回执 | 领取后 | `unknown, definite=false, receipt_lost` |
| 健康后端口易主 | 同连接服务端证明失败 | `failed, definite=true, server_proof_failed` |
| Hub 未运行且无法启动 | 连接 | `failed, definite=true, hub_unavailable` |
| 目标会话未注册/替换 | `/request` | `failed, definite=true, target_unavailable` / `target_mismatch` |
| 目标忙/草稿/提交器不可用 | 插件回执 | `failed, definite=true, busy` / `draft_present` / `composer_unavailable` |
| 切换/停止中 | `ensure_ready` 或 `/request` | `failed, definite=true, hub_switching` / `hub_draining` |
| 非 cmux 且非 SSH TTY（或旧 Hub 不支持 `ssh_tty`） | `/register` 或 `/agents/register` | HTTP 403 `not_in_cmux` / `ssh_tty_unsupported`，插件停止重试 |
| 普通 SSH TTY 不在前台 / 身份暂时无法核实 | `/request` / 排队后发放前 | 暂停投递，不删除会话记录（`not_foreground` / `identity_unobservable` 明确失败）；恢复后仅同一身份可投 |
| 普通 SSH TTY 代次/`location_id` 不符 | `/request` | `failed, definite=true, target_mismatch`，绝不投给同 TTY 新实例 |
| tmux pane/前台进程组/祖先/代次不匹配 | 注册/`/request`/`/poll` | `failed, definite=true`，旧目标不写入；无有效 location 时 403 |
| 旧 Hub/插件缺少 tmux 能力 | Lua 就绪检查 | `capability_blocked, hub_tmux_unsupported`，提示更新并重启 |
| SSH 就绪前故障（主机密钥/不可达/乱码/超长帧/断线） | 远端 verify 前 | `failed, definite=true`，零正文写出 |
| SSH 正文写出后超时/断线/回执错配 | deliver 之后 | `unknown, definite=false, receipt_lost`/`receipt_mismatch`，锁定禁止自动重试 |
| 远端生命周期校验/架构/所有权失败 | bootstrap/lifecycle | 明确失败；更新失败恢复上一版本，首次失败不改动原安装 |
