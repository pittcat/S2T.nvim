---
title: Local and SSH tmux Targets - Plan
type: feat
date: 2026-12-19
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-plan-bootstrap
execution: code
---

# Local and SSH tmux Targets - Plan

## Goal Capsule

- **Objective** 用户留在 Neovim，就能把一句话填入或提交给指定机器上的指定 AI 会话，即使该会话在后台。
- **Means** 统一选择器、主机内验身、SSH 远端代理与 Receiver 回执（KTD1–KTD5）。
- **Authority** 遵守 AGENTS.md 和 CLAUDE.md。产品行为以 R 为准，实现机制以 KTD 为准，验收以 Verification Contract 为准。
- **Execution profile** 一份变更集，按 U1–U7 顺序交付。实施者完成测试、规定的本机部署、获授权测试主机的验收和清理，维护者决定合并发布。
- **Stop conditions** 身份无法唯一确认就停止该次投递。缺少真机、麦克风、授权或独立证据时将对应验收标为 BLOCKED，继续其他项。

---

## Product Contract

### Summary

在 `:S2TTarget` 中并列选择 cmux、本机 tmux 和 SSH 主机上的 tmux。先跑通 Claude Code，再覆盖 Pi、OMP。录音、转写和润色留在发送侧，远端只接收确认后的文本及必要的投递信息。

### Problem Frame

目前绑定依赖 cmux surface。一个 surface 可容纳多个 tmux pane，远端还可能出现相同的 pane 编号。用户想从一个编辑器控制这些会话，尤其需要确认后台会话没有换人、断线后没有重复提交。

### Key Decisions

- **统一三类目标** (session-settled: user-directed — chosen over local-only or remote-only: one picker must reach both environments) Governs R1, R2.
- **只允许完整 Receiver** (session-settled: user-directed — chosen over terminal injection or hybrid fallback: preserve draft protection and matched receipts) Governs R4, R5.

### Requirements

**选择与操作**

- R1. 每个 Tabpage 可独立绑定三类目标中的一个，保留 Info、Clear、关页清理和 Tab 临时改投。
- R2. 本机结果先显示，远程按主机异步更新，确认窗始终显示主机、终端位置、客户端和状态。
- R3. 允许身份有效的非当前窗口及 detached tmux 投递，嵌套时同一接收会话只出现一次。cmux 原有可见性规则保持不变。
- R4. Claude、Pi、OMP 均通过 Receiver 支持 Ctrl-S 只填入和普通模式 Enter 提交一次。禁止 send-keys、剪贴板或其他目标兜底。
- R5. 草稿、忙碌、身份失效或能力不足时拒绝并保留正文。结果未知时要求核对，禁止自动重投。
- R6. 保留旧配置、本地粘贴和快捷键。预览不得切换焦点，无法高亮时说明原因。

**运维与验证**

- R7. 按 SSH 别名支持安装、更新、只读诊断和卸载，主机间凭据隔离。
- R8. 断线后重新核实绑定，主机故障仅影响对应目标。
- R9. 用真实录音 `hello` 验证从 Neovim 到目标客户端的全程，并保留脱敏证据。

### Key Flows

- F1. 用户选择目标，录音，核对确认窗，选择填入或提交。接收端复查状态后执行，发送端展示结果。Covers R1–R5.
- F2. 用户清除绑定或关闭页面，未提交授权作废。已发请求保留结果归属，迟到回调不得改变新目标。Covers R1, R5, R8.

### Acceptance Examples

- AE1. 本机与远端均有 %3，选择远端 detached %3 填入，只有远端输入框改变。Covers R2–R4.
- AE2. 确认前 Claude 退出回到 Shell，旧确认被拒，Shell 未收到任何字符。Covers R5.
- AE3. 提交后回执丢失，重连后客户端只有一条新增用户消息，发送端保持未知。Covers R5, R8.

### Scope Boundaries

不支持任意命令注入、Codex 投递、远端录音、自动扫描 SSH 配置或后台安装。首次覆盖本机 macOS 和 SSH Linux 测试主机。默认发现用户默认 tmux server，另允许显式配置命名 socket。未配置的 server 不猜测归属。暂不做全盘 socket 扫描，出现明确的多 server 自动发现需求再评估。

---

## Planning Contract

### Key Technical Decisions

- KTD1. **按目标来源路由**。Provider 负责列举、复核、预览，Transport 负责主机通信，dispatch 保持单次请求与回执所有权。R1, R2 (session-settled: user-directed — chosen over single-environment targeting: all three sources share selection).
- KTD2. **按主机内的真实进程绑定**。[tmux 手册](https://man.openbsd.org/tmux.1) 将 pane ID 的稳定性限定在所属 server 和 pane 生命周期内。绑定记录主机别名及远端安装实例、socket、server PID 与启动标识、pane ID、客户端 PID 与启动标识、agent、Hub 实例及注册会话。窗口序号和标题只展示。Hub 在注册、发放任务前重查 pane TTY、前台进程组和进程祖先关系，环境变量仅供定位。无法观测、多个候选或跨代一律拒绝。重启或换会话须重新选择。
- KTD3. **扩展现有 v2 能力协商**。按 docs/claude-receiver-protocol.md 保留 cmux 消息，新增 tmux 定位对象及能力位，覆盖注册、列表、授权、投递及回执关联。旧端缺能力时明确提示升级，禁止伪造 surface。R4, R5 (session-settled: user-directed — chosen over key injection: only a verified receiver may edit a draft).
- KTD4. **远端代理在主机内调用 Hub**。固定 SSH 命令启动用户级 helper，使用无 PTY、有长度上限的标准流消息。helper 只接受列举、复核、预览、投递和诊断操作。远端读取本机私有状态，执行既有签名与同连接证明，Hub 仅绑定回环。相较端口转发，这样无需复制远端长期密钥。远端按需启动并复用同用户 Hub，脱离 SSH 子进程生命周期，空闲退出沿用现有策略。
- KTD5. **发送前后分界**。只用受信配置中的 SSH 别名，拒绝选项前缀、空白与控制字符，参数数组启动。采用 [OpenSSH 配置](https://man.openbsd.org/ssh_config.5) 的 BatchMode、严格主机密钥检查、连接超时与按用户和目的端隔离的连接复用。代理先返回绑定及就绪结果，同一通道复核当前授权后才写正文。正文可能写出后，超时、断线、回执不匹配均按 unknown 处理。沿用 tests/unit/dispatch.lua 的修改并重新确认规则。正文与密钥不进 argv、诊断、日志或错误回显。
- KTD6. **显式维护接收端**。安装走独立受限入口。按远端 OS、架构选择经校验的包，暂存、校验所有权、切换、健康检查，失败恢复旧版本。保留 .s2t-install.json、agent_secrets 和 setup-agent --ensure 语义。卸载仅移除本安装拥有的内容，先撤销受影响授权，不能破坏共用 Hub 的其他客户端。

### High-Level Technical Design

```mermaid
flowchart TB
  N[Neovim] --> T[Target Manager]
  T --> C[cmux]
  T --> L[Local tmux]
  C --> H[Local Hub]
  L --> H
  T --> S[SSH helper]
  S --> P[Remote tmux topology]
  S --> R[Remote Hub]
  H --> A[Local Receiver]
  R --> B[Remote Receiver]
```

```mermaid
sequenceDiagram
  participant N as Neovim
  participant S as SSH helper
  participant H as Hub
  participant A as Receiver
  N->>S: Target identity and request ID
  S->>H: Verify instance and live target
  H-->>S: Verified
  S-->>N: Ready for this binding
  N->>S: Confirmed payload and action
  S->>H: Authenticated dispatch
  H->>A: Revalidated delivery
  A-->>H: Guard result or receipt
  H-->>S: Correlated result
  S-->>N: Result
```

| 场景 | 处理 |
|---|---|
| 两个 provider 都关闭 | 仅本地编辑，不探测 |
| 仅 cmux | 沿用旧开关和 Hub 配置 |
| 仅本机 tmux | 启动本机 Hub，零 cmux 调用 |
| 仅远端 | 不拉起本机 Hub |
| 混合 | 各主机独立刷新，按 KTD2 去重 |

- **数据流** 麦克风 → 本机录音 → 现有 ASR → 确认窗 → 目标主机 → 客户端输入框。
- **授权状态** 未绑定 → 已绑定 → 确认中 → 已发出 → 成功、拒绝或未知。清除只取消尚未发出的授权。
- **决策顺序** 来源启用 → 身份唯一 → 能力匹配 → 输入状态允许 → 执行动作。任一检查失败即返回具体原因。
- **实例生命周期** 未安装 → 安装并校验 → 按需运行 → 空闲停止。更新失败回到上个已验证版本。
- **命令入口** RemoteInstall / RemoteUpdate / RemoteDoctor / RemoteUninstall → 选定配置主机 → 对应维护操作。完整命令名均加 `:S2T` 前缀。

### System-Wide Impact

lua/s2t/core/target.lua 目前按 surface 绑定，lua/s2t/output/receiver_manager.lua 读取 cmux.enabled。两处都要解耦。Python 与 Go Hub 都依赖 CMUX_SURFACE_ID，receiver/extensions/shared.ts 也上报 surface。只改选择器会导致目标可见却无法注册。Linux 进程信息权限、macOS 前台组探测以及客户端钩子能否确认当前会话，须先用隔离真机证明，失败时按 KTD2 处理。

---

## Implementation Units

### U1. Provider routing

- **Goal** 让绑定和 Hub 启停独立于 cmux。**Requirements** R1, R6。**Dependencies** 无。
- **Files** `lua/s2t/config.lua`, `lua/s2t/core/target.lua`, `lua/s2t/output/receiver_manager.lua`, `lua/s2t/output/dispatch.lua`, `lua/s2t/output/claude.lua`, `tests/unit/target.lua`, `tests/unit/dispatch.lua`, `tests/integration/receiver_manager.lua`。
- **Approach** 先固定现有 cmux 行为。按 KTD1 增加默认关闭的 output.tmux.enabled、local_enabled、hosts[].ssh 和可选 socket 名，复用旧 Hub 设置。将授权、锁和回调索引扩到完整目标及请求代次。
- **Test scenarios**
  - 覆盖配置表五行，校对 CLI 与 Hub 启动次数。
  - 两页同编号目标互不覆盖，关页后旧回调无效。
- **Verification** 离线断言路由与生命周期，真实终端归 U7。

### U2. Local tmux and Claude

- **Goal** 在本机可靠识别 Claude。**Requirements** R3–R5。**Dependencies** U1。
- **Files** 新增 `lua/s2t/output/tmux.lua`, `tests/unit/tmux.lua`。修改 `lua/s2t/output/claude_receiver_hub.py`, `receiver/hub.go`, `lua/s2t/output/claude.lua`, `tests/integration/hub_contract.py`, `receiver/hub_test.go`, `tests/run.lua`。
- **Approach** 先在 macOS 和 Linux 核实 Claude 钩子到前台进程的映射，再按 KTD2–KTD3 给两后端加相同校验。枚举所有窗口，分离显示文本与机器标识。嵌套会话优先 tmux，无法确认内层时屏蔽外层投递。
- **Test scenarios**
  - 同一窗口链接到多个 session，结果只保留一个可选会话。
  - Covers AE2. Shell 接管、客户端重启、server 重建、TTY 不符分别拒绝旧目标。
  - 旧 cmux 客户端继续工作，缺 tmux 能力的端点显示升级提示。
- **Verification** 双后端合同结果一致，真实进程归属另由 U7 证明。

### U3. Picker and confirmation

- **Goal** 让用户在确认前看清目的地。**Requirements** R1–R3, R5, R6, R8。**Dependencies** U1, U2。
- **Files** `lua/s2t/ui/fzf/targets.lua`, `lua/s2t/ui/nui/confirm.lua`, `lua/s2t/core/orchestrator.lua`, `lua/s2t/core/doctor.lua`, `tests/integration/confirm.lua`, `tests/unit/target.lua`。
- **Approach** 分主机并发查询，限制并发数和每主机等待时间。以稳定键保留当前选择，关闭后丢弃迟到结果。清理标题控制字符，窄窗优先主机和短 ID。f 在可见 pane 上短暂显示定位提示，后台只显示位置。
- **Test scenarios**
  - 慢主机超时期间仍可选本机，刷新重排不改变 Enter 所指对象。
  - 临时改投后下一次恢复默认，Clear 后旧浮窗不能发送。
  - 后台预览不 attach，拒绝后正文仍可编辑。
- **Verification** UI 测试检查绑定和回调，实际焦点与渲染在 U7 对照。

### U4. SSH delivery

- **Goal** 经 SSH 投递给指定主机的 Claude。**Requirements** R1–R5, R8。**Dependencies** U2, U3。
- **Files** 新增 `lua/s2t/output/ssh.lua`, `scripts/s2t-remote.py`, `tests/integration/ssh.lua`, `tests/integration/remote_helper.py`。修改 `lua/s2t/output/dispatch.lua`, `tests/run.lua`, `tests/integration/external.lua`。
- **Approach** 按 KTD4–KTD5 复用远端 Hub 客户端，先在隔离目录启动 helper。验证消息长度、操作白名单、返回主机实例和请求关联。清理超时子进程，断线只刷新发现信息。
- **Test scenarios**
  - Covers AE1. 两台主机同编号路由互不污染。
  - 主机密钥变更、代理缺失、杂乱输出、超长帧或就绪前断线，正文写出次数为零。
  - Covers AE3. 写出后丢回执或回执错配，锁定重试，迟到成功不污染下一请求。
- **Verification** 模拟通道按阶段故障注入，真实 SSH 和凭据隔离归 U7。

### U5. Remote lifecycle

- **Goal** 从 Neovim 管理指定主机的 Receiver。**Requirements** R7, R8。**Dependencies** U4。
- **Files** `lua/s2t/commands.lua`, `lua/s2t/core/doctor.lua`, `scripts/s2t-remote.py`, `scripts/install-receiver-plugins.py`, `scripts/build-receiver-hub.sh`, `tests/integration/plugin_deploy.py`, `tests/integration/remote_helper.py`。
- **Approach** 按 KTD6 复用安装器。首次安装通过 SSH 标准流传输受控包到私有临时目录，无需预装 helper 或 Neovim。诊断报告系统、架构、Python、tmux、Hub、插件能力和重启要求。发现目标不触发远端更新。
- **Test scenarios**
  - 首装后重复更新，比较密钥是否相同，仅报告布尔结果。
  - 非自有目录、校验失败和不兼容架构均保持原安装。
  - 模拟切换失败恢复旧端，卸载 A 不影响 B，Doctor 前后安装文件一致。
- **Verification** 临时 HOME 检查目录 0700、私有文件 0600 和所有权，远端实装另验。

### U6. Pi and OMP

- **Goal** 将已验证的 Claude 路径扩展到两个 Go Hub 客户端。**Requirements** R3–R5, R7。**Dependencies** U5。
- **Files** `receiver/extensions/shared.ts`, `receiver/hub.go`, `receiver/hub_test.go`, `tests/integration/agent_extensions.ts`, `tests/integration/agent_extensions.lua`。
- **Approach** 沿用现有 agent secret 隔离和能力探测，扩展 KTD3 注册信息。Hub 独立查证客户端声明。Python 后端明确报告不支持这两个客户端。
- **Test scenarios**
  - 两客户端同名窗口分别填入和提交，回执不可跨 agent 匹配。
  - 排队、附件、弹窗及已有草稿均保持原状态。
  - 单端卸载撤销待投递请求，另一端继续可用。
- **Verification** 扩展测试检查保护和回执，真实客户端交互归 U7。

### U7. Live acceptance and documentation

- **Goal** 留下可复核的端到端结果。**Requirements** R1–R9。**Dependencies** U1–U6。
- **Files** 扩展 `tests/e2e/voice_agents.py`，新增 `tests/e2e/tmux_voice.py`、`docs/acceptance/tmux-targets.md`，更新 `README.md`, `README.zh.md`, `docs/claude-receiver-protocol.md`。
- **Approach** 保留原有数字口令回归。为 hello 单独按本轮录音开始后的新历史记录和新确认窗同步，替换该模式下的 extract_code、等待数字及屏幕词频断言。实录走真实麦克风，回放才使用隔离录音器。文档列出配置、主机准备、错误恢复和下述验收表。
- **Test scenarios**
  - 预置历史 hello 再运行，旧屏幕命中不得计作新消息。
  - 缺失回执、对照组或真机证据时，报告不能标为通过。
- **Verification** 验收表每行可从独立记录重算结论，离线套件不访问云服务。

---

## Verification Contract

### Offline and deployment gates

1. 根目录运行 `nvim --headless -u tests/minimal_init.lua -l tests/run.lua`，确保新增套件已注册，旧 cmux、Codex 拒绝、本地编辑、插件部署及双后端合同均实际执行。记录跳过项。
2. 在 `receiver/` 运行 `go test ./...`。涉及 Go Hub 时按 AGENTS.md 先用 `./scripts/build-receiver-hub.sh` 生成本机二进制，针对该产物复核集成测试。远端产物另按目标架构构建。
3. 测试及校验通过后，实施者执行 `./scripts/install-receiver-plugins.sh` 和 `./scripts/install-receiver-plugins.sh --verify-only`，核对模板、所有权、权限、密钥复用和 Hub。重启隔离客户端加载新版本。
4. 在授权 Linux 测试机验证首次安装、重复更新、只读诊断及版本匹配。真实跨机用例必须跨主机，localhost 仅作预检。卸载留到投递验收结束。

### Observation tools

- **nvim-mcp** 通过 list_instances、resolve_instance、inspect_instance 核对仓库、PID、socket 和代次。确认已开放的 UI 能力后观察测试实例的目标、浮窗和结果。只有 CLI 时用其验证身份，由 agent-tty 驱动隔离 Neovim。
- **tmux-mcp** 在目标主机核对 server、session、window、pane ID。用 snapshot-pane 取基线，capture-since 取增量，检查截断及代次。远端没有对应 MCP 时用测试机上的只读观测器记录同等信息。本机截图不能证明远端结果。
- **agent-tty** 使用隔离 home，doctor 检查后 create 测试终端。用 wait 等待状态，snapshot、screenshot 或 record export 留证。只驱动发送端 UI 和测试准备，禁止直接往接收端输入 hello。结束销毁自建会话。
- **独立计数** 从隔离客户端会话记录读取新增用户事件 ID，排除助手回复、工具事件和历史回显。对照 Receiver 的请求 ID、动作、会话和回执。截图用于核对输入框，不能单独证明提交次数。

### Live hello procedure

1. 在测试主机准备目标 A、另一 pane B 和另一主机的对照 C。记录版本、主机别名、server 代次、pane、客户端会话、初始草稿、用户消息数及焦点。每次使用空闲的新会话，保护用例按表预置状态。
2. 在测试 Neovim 关闭自动润色，选 A 并用 `:S2TTargetInfo` 核对。执行 `:S2TRecord`，看到录音状态后只说 **hello**，再次执行该命令停止，等待真实 ASR 确认窗。
3. 识别结果仅允许忽略大小写、外围空白及句末标点后等于 hello。其他结果记录为 ASR 失败，取消并另录。禁止手填修正充当通过。将确认窗原文记为 T，后续逐字比较 T。
4. **填入轮** 确认窗停留至少 3 秒，核对三端草稿及用户消息增量均为零，再按 Ctrl-S。A 输入框等于 T，新增用户消息 0，收到一份匹配的 filled 成功回执。B、C 的输入和新增用户消息均无变化。
5. **提交轮** 换干净会话并重新绑定，重取基线，重复录音及确认前零投递检查。普通模式按 Enter，仅在同一确认窗仍处于发送中时再按一次验证防重。若成功过快，在延迟回执用例补测。A 只新增一条内容为 T 的用户消息，收到一份对应 submitted 成功回执。B、C 增量均为 0。
6. 每轮从确认起观察至请求终态，再跨一个完整配置投递超时窗口复查计数和焦点。超时未决按 R5 处理，禁止为获取绿色结果重复发送。后台用例先记录 detached 状态和投递结果，再允许重新连接查看。

### Acceptance matrix

每个正向组合独立执行填入和提交两轮。本机 tmux 与真实 SSH tmux 的 Claude 至少各完成一次双轮现场麦克风实录。其余组合允许回放同一段实录 hello 经真实 ASR，注明来源。合成 WAV 和模拟 ASR 单列回归结果。

| ID | 准备与动作 | 通过条件 |
|---|---|---|
| V1 | cmux、仅本机 tmux、SSH tmux 分别跑 Claude 的 Python 与 Go Hub | 6 组双轮全过，仅 tmux 时无 cmux 调用 |
| V2 | 三类目标分别跑 Go Hub 的 Pi 和 OMP | 6 组双轮全过，Python 明示不可用 |
| V3 | 本机和 SSH 分别切到其他 window、完全 detach 后跑 Claude | 4 组双轮全过，attached 数与焦点不变 |
| V4 | cmux 内嵌 tmux，两个 server 或主机各含 %3，执行 AE1 和 f | 同一会话仅一行，高亮或位置提示准确，只有所选目标变化 |
| V5 | 两个 tab 不同绑定，临时 Tab 改投，随后清除或关页 | 临时发送只到临时目标，默认绑定不变，旧授权失效 |
| V6 | 各客户端分别保留草稿或忙碌，再尝试两种动作 | 明确拒绝，草稿不变，无额外用户消息，发送端保留 T |
| V7 | 确认窗打开后退出 Claude、重建 pane、重启 server 或更换会话 | AE2 成立，旧请求不写 Shell 或新客户端 |
| V8 | 一台 SSH 主机离线，另一台在线，打开后立即选择本机 | 本机在离线超时前可操作，在线主机可投递，迟到结果不抢选中项 |
| V9 | 测试代理分别在正文前断线、客户端已提交但返回回执前断线 | 前者零投递，后者符合 AE3，重连复核且无重放 |
| V10 | 测试机更新失败回滚，再卸载，另查本机与对照主机 | 旧版恢复且可用，卸载后目标不可用，其他安装与凭据未变 |
| V11 | 禁用全部目标或清除绑定后录音，检查复制、粘贴、取消 | 本地行为不变，无跨主机请求，无原缓冲区误写 |

### Evidence and rollback

在 `docs/acceptance/<run-id>/report.md` 每个组合每轮一行，列出用例、版本、音频来源、目标短标识、动作、请求关联、回执、A/B/C 消息增量、草稿比较、焦点、证据路径和 PASS / FAIL / BLOCKED。只保存脱敏比较结果和裁剪过的测试画面。删除临时音频、会话副本和测试代理，不提交原始日志或凭据。

任何串发、重复、凭据外泄或保护失效均停止发布。禁用 tmux、撤销旧授权，保留未知结果供核查。恢复上一套匹配的 Hub、插件和扩展，按安装校验流程复核，再跑 cmux 和本地回归。仅清理本轮创建的资源。

---

## Definition of Done

- U1–U6 的离线与部署检查有实际执行记录，每单元达到对应 Verification。
- U7 的 V1–V11 全部通过，实录、回放和模拟证据可区分。任何缺项、FAIL 或 BLOCKED 都不能宣称全量验收通过。
- 双语使用说明、协议、诊断和回滚与实际行为一致。已清除实验代码、临时安装及无关改动。
