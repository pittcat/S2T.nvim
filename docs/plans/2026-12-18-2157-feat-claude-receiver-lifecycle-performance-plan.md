---
title: "S2T.nvim Claude Receiver Lifecycle and Performance - Plan"
type: feat
date: 2026-12-18
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-plan-bootstrap
execution: code
---

# S2T.nvim Claude Receiver Lifecycle and Performance - Plan

## Goal Capsule

- **目标** 用户在 cmux 里照常运行 `claude`，开十个会话也能从 Neovim 把语音准确送到选中的输入框，空闲时无需照管后台服务。
- **方案** 用户级安装、按需共享 Hub、长轮询、按同一协议迁移到 Go，见 KTD1–KTD6。
- **决策依据** R1–R7 规定用户行为，KTD 规定实现机制。既有授权约束沿用 `docs/cmux-compatibility.md`。
- **交付** 一个 PR，按 Python 自动化、通信优化、Go 替换三个阶段验收。开发者交付测试和测量报告，维护者据此决定默认后端及发布。
- **停止条件** 无法核对身份、保护草稿或确认回执时停止投递。缺少真机证据或未达性能目标时保留 Python 路径，暂停默认切换。

---

## Product Contract

### Summary

一次配置后，用户可在目标列表看到哪些 Claude 会话已连接。S2T 在首次需要时管理本机接收服务，闲置会话减少唤醒。后端替换对日常命令和绑定方式透明。

### Problem Frame

cmux 能发现终端，但当前 `:S2TTarget` 无法证明 Claude 已加载接收插件。用户需要手动生成插件、运行服务并给每个 Claude 进程添加启动参数，遗漏任一步都可能到提交时才发现。关闭普通通知还会隐藏集成禁用的提示。

现有插件每 150 ms 轮询一次。此前本机短测中，0、1、10 个模拟客户端对应的 Python Hub RSS 中位数约为 27.73、27.97、28.16 MiB，CPU 约为单核的 0.04%、0.49%、5.45%。样本仅覆盖服务端，未计算十个真实 Claude 进程的增量。既有 Claude Code 2.1.352 隔离验证使用模拟窗口标识和本地模型接口，普通文本成功，斜杠命令出现过 `submit_error`。

### Requirements

**安装与生命周期**

- R1. 用户主动完成一次安装后，新的 cmux 交互会话通过普通 `claude` 启动即可接收，支持恢复会话和卸载。
- R2. 同一用户、同一接收配置下，多个 Neovim 和 Claude 会话共享一个按需启动的 Hub。关闭单个编辑器不打断其他窗口的会话。
- R3. cmux 集成默认关闭，关闭状态的 Neovim 不安装、不拉起服务、不发出远端请求，本地录音、粘贴和复制照常工作。

**可用性与安全**

- R4. 选择器、目标信息和 `:S2TDoctor` 显示接收状态、阻断原因和下一步。显式执行命令时即使 `ui.notify=false` 也有可见结果。
- R5. 仅在用户确认且原 Tabpage 的绑定、会话身份和可见性仍然有效时投递。保留忙碌和草稿保护，未知结果禁止自动重发。
- R6. 未认证的服务或会话不得获得正文。凭据、转写内容和完整进程环境不得出现在日志、参数或诊断报告中。

**性能与兼容**

- R7. Python 和 Go 共享同一套协议、配置和错误语义，支持切回 Python。报告须区分服务端成本和 Claude 加载插件的增量。

### Success Criteria

| 验收项 | 最终目标 | 口径 |
|---|---|---|
| 日常手动启动服务 | 0 次 | 一次安装后，包含重新登录后的首次使用 |
| Hub 数量 | 1 个 | 同一配置、两个编辑器、十个会话同时使用 |
| Hub RSS | ≤ 15 MB | 十会话稳态空闲，采样最大值，按 15,000,000 字节计 |
| Hub 空闲 CPU | ≤ 0.5% | 十会话，单核为 100%，计入服务派生进程 |
| 投递延迟 P95 | ≤ 100 ms | 热连接下，从 Lua 发出请求到收到匹配的成功回执，填入和提交分别统计 |

### Acceptance Examples

- AE1. Covers R1, R2. 先开两个 Claude，再开两个 Neovim，同时查目标。两边都看到同一组已注册会话，退出一个编辑器后另一边仍能发送。
- AE2. Covers R4, R5. 同一窗口重启 Claude 后，旧绑定失效。用户能看到原因，重新选择前文本留在确认框。
- AE3. Covers R5. 接收端已提交但回执中断，界面提示结果未知。重启 Hub 或切换后端都不会再提交一次。

### Scope Boundaries

首批验收针对 macOS、cmux 和 Claude Code 交互终端。保留手动 `--plugin-dir` 作为兼容入口。排除 Codex 协议扩展、语音识别改动、斜杠命令执行和真实模型回复耗时。禁止通过模拟键盘或直接向终端注入文本绕过校验。

不增加系统级常驻守护程序。只有按需拉起无法满足登录后首次使用，才重新评估系统服务。用户级插件独立于 Neovim 配置，彻底停止插件活动需显式禁用或卸载。

---

## Planning Contract

### Key Technical Decisions

- KTD1. **先稳定 Python，后切换 Go。** R7 以两端共享的黑盒样例为准。协议演进在 Python 阶段完成，替换 Hub 时冻结 Lua 和 JS 的通信逻辑。(session-settled: user-approved — chosen over an immediate Go rewrite: isolate transport costs and preserve a working fallback)
- KTD2. **用户主动安装一次。** 按 [Claude Code 安装说明](https://code.claude.com/docs/en/plugins/install) 采用本地 marketplace 和用户作用域。安装仅由显式命令触发，说明跨项目影响并保留 Claude 的信任确认。只登记 S2T 自己的来源和插件，遵守已有禁用设置及组织策略。用户级安装能否执行当前 function hooks 必须实测，单看安装列表不算成功。
- KTD3. **服务自己持有单实例锁。** 以规范化的状态文件路径区分配置，初始化与服务生命周期分别加操作系统文件锁。启动竞争者等待已启动实例就绪。通过回环地址、服务标识、受保护的状态查询和协议版本确认实例。未知端口占用时停止，不杀进程、不发送控制令牌给未知监听者。控制查询前由服务以共享密钥对随机挑战作答，旧服务缺此能力时仅提示手动升级或继续旧版手动流程。
- KTD4. **限制凭据和会话范围。** 复用现有状态文件，原子写入，目录 0700、文件 0600。安装产物只含注册地址和 bootstrap 凭据，控制令牌只留在状态文件。检查实际安装副本及缓存权限，无法保证时中止安装。保留 PID、UID、交互会话登记、workspace、surface 和 session ID 的联合校验。用户级插件在非 cmux 场景不得持续重试注册。
- KTD5. **优先在现有 HTTP 接口上长轮询。** 每会话至多一个等待请求，条件变量唤醒时释放共享锁并重新核验身份。用服务端等待上限、客户端截止时间、会话过期时间逐级递增的关系替换现有 2 秒竞态。失联时指数退避并加抖动。先验证 JS 超时后底层请求能否结束，禁止累积悬挂请求。旧客户端省略等待参数时仍立即返回。调整短轮询间隔容易增加交付延迟，暂不引入依赖新插件 API 的 WebSocket。
- KTD6. **按会话精确关联状态。** 列表一次批量读取在线记录，独立展示可见性和接收状态。无法从证据区分插件未安装、被禁用或未加载时只显示“未注册”。最终授权由发送时的最新拓扑和接收端检查决定。

### High-Level Technical Design

**组件与所有权**

```mermaid
flowchart TB
  N1[Neovim A] --> H[单个本机 Hub]
  N2[Neovim B] --> H
  C1[Claude A 插件] --> H
  C2[Claude B 插件] --> H
  H --> S[私有配置和内存会话表]
```

**首次使用与服务生命周期**

```mermaid
stateDiagram-v2
  [*] --> Stopped
  Stopped --> Starting: 首次查目标或已绑定发送前
  Starting --> Ready: 锁持有者完成认证
  Starting --> Blocked: 端口冲突或认证失败
  Blocked --> Starting: 用户修复后再次使用
  Ready --> Draining: 显式停止或更换后端
  Draining --> Stopped: 在途请求结算并释放锁
  Ready --> Stopped: 异常退出
```

**安装和重连判断**

```mermaid
flowchart TB
  A{已启用集成} -->|否| B[显示启用方法]
  A -->|是| C{已完成安装或手动配置}
  C -->|否| D[引导一次安装]
  C -->|是| E{Hub 可信且可用}
  E -->|否| F[仅在未运行时启动并复查]
  E -->|是| G{当前会话已注册}
  G -->|否| I[等待注册或提示重新启动 Claude]
  G -->|是| J[检查可见性]
```

**定向投递**

```mermaid
sequenceDiagram
  participant N as Neovim
  participant H as Hub
  participant C as Claude
  C->>H: 注册并等待任务
  N->>H: 已确认请求与绑定版本
  H-->>C: 唤醒匹配会话
  C->>C: 检查忙碌和草稿
  C->>H: 回传请求结果
  H-->>N: 返回匹配回执
```

**正文生命周期**

```mermaid
flowchart LR
  A[确认框] --> B[内存待投递项]
  B -->|领取一次| C[接收插件]
  B -->|领取或超时| D[清除服务端正文]
  C --> E[输入框或提交]
```

**协议边界与兼容模式**

| 接口 | 调用方 | 兼容要求 |
|---|---|---|
| `/health` | 管理端 | 增加版本、能力和随机挑战证明，不返回密钥 |
| `/status` | Lua | 控制认证后按会话返回存活和更新时间 |
| `/register` | JS | 验证启动凭据和进程身份，签发短期会话令牌 |
| `/poll` | JS | 仅双方支持时携带等待时间，拒绝重复等待 |
| `/request` | Lua | 保留请求 ID、目标版本、动作、会话三元组和超时 |
| `/result` | JS | 仅接受原会话当前请求的回执，丢弃迟到或重复结果 |

### System-Wide Impact

KTD3 的认证也覆盖插件注册。现有客户端会关闭 HTTP 连接，不能把一次健康检查当作后续连接的身份证明。U1 为控制端和插件分别定义带随机数、角色和有效期的请求认证，禁止在新协议中直传长期密钥。U2 在 Lua 发送正文的同一连接上先验证服务端证明。U3 先验证 hook 环境能完成认证再启用自动安装。旧版手动配置只在明确选择的兼容模式下运行，认证失败不能触发自动降级。

KTD4 的会话筛选优先使用 hook 可见的 cmux 环境标识。若目标版本无法在本地判断，Hub 明确返回 `not_in_cmux` 后本会话停止注册。服务离线时只能退避探测，须单独报告这部分开销。

### Risks and Dependencies

现有 `lua/s2t/output/claude_receiver_hub.py` 使用 `lsof`、`ps` 和 Claude 会话登记文件确认身份。Go 实现必须保留同等证据。缺少依赖或无法归属时，诊断显示缺失项并拒绝写入。版本参考 `docs/acceptance/20261216-225749/report.md`，旧版结果不能替代目标版本验证。

长轮询降低请求频率，但 Python 线程仍可能占用常驻内存。先测等待连接、文件描述符及会话反复退出后的增长。若目标版本无法可靠等待，保留兼容短轮询并记录未达标项，暂停默认切换。

---

## Implementation Units

### U1. Freeze the wire contract and baseline

- **目标与依赖** R5–R7，KTD1。无前置依赖。先固定现有行为和测量方法。
- **文件** 新增 `docs/claude-receiver-protocol.md`、`tests/integration/hub_contract.py`、`tests/bench/receiver.py`。参照 `tests/integration/claude_adapter.lua` 和 `tests/fixtures/receiver.py`。
- **做法** 写明接口字段、认证、错误分类和超时归属。黑盒测试从进程外选择后端，模拟器只提供负载，不替代真实进程验证。
- **测试与验收**
  1. 记录原版 0、1、10 会话基线，分离启动、空闲、投递阶段。
  2. 错误令牌、目标错配和重复回执均不能完成另一请求。
  3. 领取前超时与领取后丢回执得到不同结果，报告能定位失败阶段。

### U2. Manage the shared Python Hub

- **目标与依赖** R2、R3、R6、R7，依赖 U1。按 KTD1、KTD3 管理 Python 实例。
- **文件** 修改 `lua/s2t/output/claude_receiver_hub.py`、`lua/s2t/output/claude.lua`，新增 `lua/s2t/output/receiver_manager.lua` 和 `tests/integration/receiver_manager.lua`，接入 `tests/run.lua`。
- **做法** 沿用 `receiver_settings` 的路径解析。异步启动独立进程，合并并发启动请求，在发送授权消费前完成就绪检查。周期清理死亡或过期记录，唤醒在途等待者。只允许经过认证的管理操作停止自管实例。
- **测试与验收**
  1. Covers AE1. 两个独立 Neovim 同时冷启动，仅一个 PID 持锁，关闭先启动者后另一个可用。
  2. 状态损坏、陌生监听者、服务崩溃与旧版本分别产生可诊断结果，不覆盖凭据或误杀进程。模拟健康检查后端口易主，替代进程拿不到正文或长期密钥。
  3. 会话直接退出且不再轮询，记录在清理周期后消失。禁用集成时进程启动次数为零。

### U3. Install the receiver once

- **目标与依赖** R1、R3、R6，依赖 U2。按 KTD2、KTD4 使普通启动生效。
- **文件** 修改 `lua/s2t/commands.lua`、`lua/s2t/output/claude_receiver_hub.py`、`lua/s2t/output/claude_plugin/hooks/receiver.js` 和 `lua/s2t/output/claude_plugin/.claude-plugin/plugin.json`。新增 `tests/e2e/claude_install.py`。
- **做法** 先在独立用户配置中验证本地来源安装与 hook 加载。提供显式安装、更新和卸载入口，追踪归属和模板版本。升级或轮换凭据时刷新安装副本并提示重启受影响会话。拒绝覆盖非本插件目录。
- **测试与验收**
  1. 干净环境安装一次，跨两个项目普通启动和恢复会话都能注册。已有会话未加载时明确提示。
  2. 用户取消、受策略限制、重复安装、原有手动配置和卸载均保留无关设置，旧令牌在轮换后失效。
  3. 非 cmux 终端经识别后停止请求。Hub 暂不可达时检查退避，恢复后 cmux 会话自动注册。

### U4. Show delivery readiness

- **目标与依赖** R3–R6，依赖 U2、U3。按 KTD6 在录音前暴露不可用原因。
- **文件** 修改 `lua/s2t/core/target.lua`、`lua/s2t/ui/fzf/targets.lua`、`lua/s2t/commands.lua`、`lua/s2t/output/dispatch.lua`。扩展 `tests/unit/target.lua`、`tests/unit/dispatch.lua`、`tests/integration/confirm.lua`。
- **做法** 只读诊断与显式修复分离。显式命令使用可见的命令回显或报告窗口。区分禁用、无配置、服务不可达、未注册、身份失效、隐藏和已连接。保留不可用行供排错并阻止误发。
- **测试与验收**
  1. Covers AE2. 换会话、切 Tab、关页或刷新乱序时，旧结果不能改变当前绑定。
  2. `ui.notify=false` 下三个 Target 命令和 Doctor 均可见，诊断不启动服务且无敏感字段。
  3. 模拟在线后目标变忙、出现草稿或隐藏，确认框保留原文。Codex 与本地操作保持原行为。

### U5. Reduce idle traffic

- **目标与依赖** R2、R5–R7，依赖 U1–U4。按 KTD5 优化 Python 和接收插件。
- **文件** 修改 `lua/s2t/output/claude_plugin/hooks/receiver.js`、`lua/s2t/output/claude_receiver_hub.py`、`tests/integration/hub_contract.py` 和 `tests/bench/receiver.py`。
- **做法** 分离等待和投递截止时间，存活判断覆盖有效等待期。任务到达立即唤醒，结束或断线时释放资源。连接失败只重试注册和等待，不重放正文。
- **测试与验收**
  1. 十个等待者中只唤醒被选中的会话。任务早于等待到达时同样只领取一次。
  2. Covers AE3. 模拟断线、睡眠唤醒、超时和迟到结果，确认无重复提交或悬挂线程。
  3. 新旧客户端混用时检查短轮询兼容性。用同机数据报告优化前后每秒请求、CPU、内存和延迟。

### U6. Replace the Hub behind the same protocol

- **目标与依赖** R2、R5–R7，依赖 U5。按 KTD1、KTD3、KTD4 完成 Go 替换和回退。
- **文件** 新增 `receiver/go.mod`、`receiver/main.go`、`receiver/hub.go`、`receiver/hub_test.go`。修改 `lua/s2t/output/receiver_manager.lua`、`lua/s2t/config/defaults.lua`、`lua/s2t/config/schema.lua`、`tests/integration/hub_contract.py`。
- **做法** Go 标准库实现服务端，沿用状态文件与跨语言互斥锁。提供明确的后端选择和可信本地二进制路径。切换时阻止新投递，结算在途任务，再释放锁启动替代实例。旧配置和手动管理的实例不自动接管。
- **测试与验收**
  1. 同一组黑盒向量对照两种实现，身份、回执、取消和超时语义一致。Go 并发测试检查数据竞争。
  2. Covers AE3. Python → Go → Python 后原插件自动重新注册。任一步失败都不同时运行两个后端。
  3. 二进制缺失、架构不符或版本不兼容时显示原因，恢复已验证的 Python 实例，不重放请求。

### U7. Validate everyday use and publish evidence

- **目标与依赖** R1–R7，依赖 U6。验证真实工作流和默认切换条件。
- **文件** 扩展 `tests/e2e/claude_install.py`、`tests/e2e/report-template.md`、`docs/cmux-compatibility.md`、`README.md`、`README.zh.md` 和 `doc/s2t.txt`。新增 `docs/acceptance/claude-receiver-performance.md`。
- **做法** 记录首次安装、普通启动、卸载、诊断、手动兼容方式和本机 Go 构建及回退流程。明确可复现的系统、版本、测试负载与默认后端。
- **测试与验收**
  1. Covers AE1, AE2. 在真实 cmux 中按下节矩阵验证两个编辑器、十个新会话和重启恢复。
  2. Covers AE3. 独立记录每个故障的最终界面、接收次数和回退结果。
  3. 对比禁用插件、Python 原版、Python 优化版、Go 版，报告列明未覆盖场景。

---

## Verification Contract

**回归** 按 `docs/cmux-compatibility.md` 使用 `nvim --headless -u tests/minimal_init.lua -l tests/run.lua`。新增黑盒和安装测试分别覆盖协议及用户安装，补充 Go 模块的 `go test -race ./...`。模拟器不能证明 hook 加载、进程归属或实际输入框变化。

**真机** 使用专用 cmux 工作区、隔离配置和本地模型替身。先核对目标 PID 和窗口，再送唯一普通文本标记。验证 Enter 提交、Ctrl-S 填入、草稿保护和无串投。核对终端与接收回执，模型重试次数不能当作用户提交次数。记录 Claude Code、cmux、Neovim、Python、Go 和 macOS 版本。

**测量** 同一台机器、同一电源模式，每组预热 60 秒，空闲采样 10 分钟，每秒一次，独立重复三轮。用累计 CPU 时间差除以墙钟时间，记录 RSS 中位数和峰值。分别测试 0、1、10 个客户端。真实十会话组与相同配置关闭插件的对照组比较 Claude 总 RSS、CPU 和唤醒次数，单列 Hub 及子进程成本。另做一小时会话反复开关测试，记录残留会话、线程、文件描述符和内存趋势。

**延迟与正确性** 每轮每种动作至少 100 次，轮换十个目标，清空测试草稿并等待空闲后再发下一条。按最近秩统计 P95，单列冷启动和重连。正常样本中任何丢失、重复、错投或未知回执均判失败。故障注入独立统计，不用模拟数字代替真机结果。

**切换与回退** 每轮均满足 Success Criteria、权限检查和回归后才把 Go 设为默认。若失败，保留 Python 并记录差距。切换期间禁止发送，恢复后先查状态再由用户确认新请求。

---

## Definition of Done

- U1–U4 的协议、安装、共享服务和诊断均有对应测试，AE1–AE3 有独立证据。
- U5–U7 提交可复现的测量报告，明确默认后端和回退结果。未达最终指标时只报告已通过的阶段。
- 中英文文档与实际命令一致，测试结束清理临时工作区、进程、安装副本、凭据及放弃的实验代码，保留用户既有配置和会话。
