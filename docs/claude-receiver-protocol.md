# S2T Claude 接收端协议（Protocol v2）

本文件冻结 Lua 控制端、Claude Code 会话接收插件与本地 Hub（Python / Go 两种后端）之间的
线协议、认证、生命周期和错误语义。行为回归以 `tests/integration/hub_contract.py`（同一组黑盒
向量分别运行 Python 与 Go 后端）和 `tests/integration/plugin_js.py` 为准。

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

- 运行元数据写入 `<state>.runtime.json`（`0600`），只含 `pid/port/protocol/version/backend/
  instance_id/managed/started_at`，不含凭据。
- 单实例锁：`<state>.init.lock` 串行化状态初始化；`<state>.serve.lock` 由 Hub 进程持有
  （操作系统 `flock`，Python/Go 互通）。竞争启动者等待已启动实例通过挑战校验后就绪，随后
  输出 `ALREADY_RUNNING pid=… port=…` 并以 0 退出；锁被未知进程持有时以 3 退出并报告
  `lock_held`，不会杀进程。端口被占用时以 2 退出并报告 `port_in_use`。
- 会话身份在注册时联合校验：连接客户端 PID（`lsof`）、当前 UID（`ps`）、Claude 会话登记
  文件 `<sessions_dir>/<pid>.json`（`kind=interactive` 且 `sessionId` 匹配）、`ps eww` 中仅
  读取的 `CMUX_SURFACE_ID` / `CMUX_WORKSPACE_ID`。非 cmux 终端返回 `not_in_cmux`，插件停止
  本会话后续注册重试。长时间等待被唤醒投递正文前再次核验身份。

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
  managed, draining, capabilities`；带 challenge 时附加 `challenge, proof`。
- 400 `invalid_challenge`。

### POST /register（bootstrap）

- 请求体 `{}`（签名覆盖空对象原始字节）。
- 成功 200：`ok, protocol, key_id, session_secret, credential_expires_at_ms,
  server_wait_max_ms, session_expires_ms`。
- 同一存活且身份未变（pid/session_id/surface_id/workspace_id 相同且存活校验通过）的会话再次
  注册视为短期凭据刷新：保留在途 pending，追加新的 key 别名；身份变化或旧记录失效则旧记录
  移除，其在途请求按未知结果结算。
- 错误：403 `not_in_cmux`、403 `identity_unavailable`。

### POST /poll（session）

- 请求体 `{"wait_ms": <int>}`，可省略（旧客户端省略时立即返回，等价 `0`）。`wait_ms` 被钳制到
  `server_wait_max_ms`。
- 每会话至多一个等待请求；等待中的会话再次 `/poll` 返回 409 `poll_in_progress`。
- 有未投递 pending 时立即交付一次：`{"ok":true,"next":{"request_id","target_version","action",
  "text"}}`，随后清除服务端保存的正文；重复轮询返回 `next:null`。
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
  target{session_id, surface_id, workspace_id}, timeout_ms?`。
- 校验：缺少必填字段/空文本/非法动作 -> 400 `invalid_request`。
- 路由匹配：`session_id` + `surface_id`（不匹配返回 `target_mismatch`）+ `workspace_id`；
  无存活匹配返回 200 `target_unavailable`（失败且 `definite=true`）。
- 同目标已有 pending 返回 `in_flight`（`definite=false`）；Hub 正在 drain 返回 `hub_draining`
  （`definite=true`）；目标已有存活等待者时只唤醒该会话。
- 等待回执至多 `timeout_ms`（钳制 100..60000，默认 4000）：
  - 正文未投递即超时：`status="failed", definite=true, code="target_timeout"`；
  - 已投递后超时/丢回执：`status="unknown", definite=false, code="receipt_lost"`。
- 控制连接在正文未投递前断开会取消待投递项；切换/停止期间禁止新投递。

### POST /status（control）

- 返回 `ok, service, protocol, version, backend, instance_id, managed, draining, pid, port,
  server_wait_max_ms, session_expiry_ms, sessions[]`。
- 每会话字段：`pid, session_id, surface_id, workspace_id, name, live, registered_at,
  updated_at, last_poll_age_ms, waiting, pending_request_id, pending_action,
  pending_delivered`。不包含凭据或正文。

### POST /control/shutdown（control）

- 请求体 `{"drain_ms": <int>}`；立即设置 `draining` 拒绝新 `/request`，等待在途 pending 结算
  （完成回执或到达 drain 上限），随后释放监听与锁并正常退出。仅经控制认证且调用方已核验
  实例管理标记的自管实例会被管理器停止；手动 `serve` 实例 `managed=false` 不会被自动接管/停止。

### 回执规范化

失败码默认消息表：`busy, draft_present, composer_unavailable, fill_failed, fill_unverified,
submit_error, submit_unverified, unsupported_action, receipt_lost, target_timeout, in_flight,
hub_draining, identity_invalid`。`ok=true` 时 `status` 归并为 `filled`（fill）或 `submitted`
（submit）、`definite=true`、无 `code`；`definite=false` 且非 unknown 时归一为 `unknown`。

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

## 5. 错误分类速查

| 场景 | 阶段 | 结果 |
|---|---|---|
| 未投递超时 | 等待会话领取前 | `failed, definite=true, target_timeout` |
| 已投递无回执 | 领取后 | `unknown, definite=false, receipt_lost` |
| 健康后端口易主 | 同连接服务端证明失败 | `failed, definite=true, server_proof_failed` |
| Hub 未运行且无法启动 | 连接 | `failed, definite=true, hub_unavailable` |
| 目标会话未注册/替换 | `/request` | `failed, definite=true, target_unavailable` / `target_mismatch` |
| 目标忙/草稿/提交器不可用 | 插件回执 | `failed, definite=true, busy` / `draft_present` / `composer_unavailable` |
| 切换/停止中 | `ensure_ready` 或 `/request` | `failed, definite=true, hub_switching` / `hub_draining` |
| 非 cmux | `/register` | HTTP 403 `not_in_cmux`，插件停止重试 |
