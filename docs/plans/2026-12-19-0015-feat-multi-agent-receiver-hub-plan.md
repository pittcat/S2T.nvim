---
title: "S2T.nvim Receiver Hub for Codex, Pi, OMP and Claude Code - Plan"
type: feat
date: 2026-12-19
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-plan-bootstrap
execution: code
---

# S2T.nvim Receiver Hub for Codex, Pi, OMP and Claude Code - Plan

## Goal Capsule

- **目标** 用户在 Neovim 确认语音转写时，能看清哪个已有会话将收到文字、能否先填入，以及发送后实际发生了什么。
- **方案** 共用一个本地 Go Hub，优先验证 Codex 的现有会话接入，Pi 与 OMP 共用扩展逻辑，保留 Claude Code 现有路径。见 KTD1–KTD5。
- **边界** R1–R8 约束用户体验。缺少会话身份或动作证据时停用对应能力，继续其他客户端工作。不得把受限模式计为原计划的完整验收。
- **交付** 一个 PR。开发者提交分客户端、分版本的脱敏记录，维护者复核后决定发布范围。

---

## Product Contract

### Summary

沿用现有录音、润色和目标选择流程。分别展示各会话的填入、提交或受限发送能力。Codex 优先验证原终端会话能否接收消息，Pi 和 Oh My Pi 分别验收完整操作。

### Problem Frame

当前 Claude Code 能接收转写，Codex 只能通过进程定位终端。用户可能在录音期间切换线程，原进程和窗口仍然存在。此时向错误线程发送，或把排队提示当作送达，都会让用户难以判断是否应该重发。

### Key Decisions

- **四端共用接收服务** (session-settled: user-directed — chosen over a Codex-only plan: include Pi and OMP while preserving Claude Code). Governs R1, R2, R3.

### Requirements

**选择与动作**

- R1. 同一安装实例的多个 Neovim 共用一个本地服务。现有 Claude Code 配置和关闭集成时的本地行为保持兼容。
- R2. 每个 Tabpage 独立绑定。选择器与确认框显示客户端、工作区、终端、短会话标识、可用动作或阻塞原因。预览、切换和取消不投递、不抢焦点。
- R3. 完整模式下 Ctrl-S 只填入，普通模式 Enter 只提交一次最终文本。插入模式 Enter 仍换行。Pi、OMP 和 Claude Code 分别验证这两种动作。
- R4. 完整模式遇到已有草稿、忙碌、排队、授权弹窗或状态未知时拒绝写入。目标退出、换线程、身份不明时所有模式均拒绝。

**受限模式与恢复**

- R5. Codex 仅发送模式默认关闭。显式启用后，每次由用户再次确认具体线程和“无法检查草稿，可能直接开始新轮次”的风险。Ctrl-S 始终拒绝，完整模式失败不得自动转入此模式。
- R6. 分开显示已填入、已提交、已受理待核对、明确失败、结果未知。后三种保留文本与目标。已受理和结果未知均需人工核对，不自动重发。
- R7. 正文、凭据不得进入进程参数、诊断日志或无关会话。禁止向 Shell 模拟粘贴或回车。
- R8. 用户能分别安装、诊断和停用接收扩展。停用后立即撤销未发出的投递，已发出的请求按 R6 处理。

### Acceptance Examples

- AE1. Covers R2–R4. 两个同名 OMP 会话中只选第二个，填入两行中文。第二个出现完整草稿且没有新轮次，随后提交请求因草稿存在而拒绝。
- AE2. Covers R4–R6. Codex 在预览后原地切换线程，二次确认也不能向任一线程发送。文本仍可复制。
- AE3. Covers R5–R6. 受限通道只确认入队，界面提示用户去目标核对。连续按 Enter 不产生第二条消息。

### Scope Boundaries

本轮面向 cmux 内已有交互会话。排除桌面版、群发、重建会话、维护 Codex 分叉及改动语音识别服务。保留 `docs/plans/2026-12-16-2233-feat-cmux-agent-voice-input-plan.md` 的完整模式标准。R5 是独立的可选方案。

---

## Planning Contract

### Assumptions

按现有实现优先扩展 Go。R5 作为待证实的产品选项规划，用户尚未明确选择放宽草稿检查。发布此选项前须确认该取舍，未确认则只交付诊断。无需等待该决定即可开展 U1–U6 的验证与其余客户端开发。

### Key Technical Decisions

- KTD1. **沿用单实例协议**。按 `docs/claude-receiver-protocol.md` 保留 v2 回环监听、服务证明、签名、短期凭据、长轮询和单实例锁。Go 增加能力声明与独立注册入口。旧入口固定归属 Claude，缺少新能力声明的 Hub 只开放原功能。当前默认 Python 保持不变，启用多端时显式选择 Go。
- KTD2. **在注册和交付两次验证身份**。服务端把连接 PID、进程启动标识、UID、cmux 工作区与 Surface、客户端、原生会话 ID 和注册代次绑定到同一凭据。Claude 保留登记文件校验。Pi 和 OMP 各用独立安装密钥，结合进程身份和扩展在当前上下文读到的会话 ID。密钥仅交给对应接收扩展，禁止分发控制密钥。扩展属于同用户可信代码，进程验证无法隔离同进程恶意扩展。切换、重载或退出使旧代次失效，正文交付前复核连接，写入前扩展再核对当前会话。
- KTD3. **Codex 按证据选通道**。本机 0.160.0 帮助只证明有 queue 命令。仓库 `docs/cmux-compatibility.md` 记录 0.177.4 有草稿时仍开新轮次。两份证据分开使用。[App Server](https://developers.openai.com/codex/app-server/) 的 turn/start 能向线程发起轮次，尚未证明它能控制独立 TUI 的草稿。优先验证已连接同一服务的 TUI 能否共享线程事件。用[会话钩子](https://developers.openai.com/codex/hooks/)作为身份线索，单次启动通知不足以证明持续绑定。仅有 PID、最近活跃记录或名称时停止。只支持通过 --message 参数传正文的 queue 按 R7 排除。
- KTD4. **扩展在客户端内执行动作**。依据 [Pi 扩展文档](https://github.com/badlogic/pi-mono/blob/main/packages/coding-agent/docs/extensions.md)、[OMP 扩展文档](https://github.com/can1357/oh-my-pi/blob/main/docs/extensions.md)与 [OMP UI 类型](https://github.com/can1357/oh-my-pi/blob/main/packages/coding-agent/src/extensibility/hooks/types.ts)，共用传输和动作判断，独立处理生命周期。只注册交互主会话。核实弹窗、待处理消息和附件后，同一同步操作内读取草稿并写入，填入后回读。提交须关联本次请求与用户消息事件，单凭 sendUserMessage 返回只能证明调用已发起。无可靠关联则不开完整提交。
- KTD5. **按动作验证回执**。Hub 取已验证版本能力、当前注册声明和用户许可的交集。按目标串行，沿用请求 ID、目标版本与动作，再校验注册代次。重复请求只查询原结果，超时后不重排。受理单独处理，避免 `lua/s2t/output/dispatch.lua` 将其归入成功。禁用动作在 Lua 与 Hub 双方拒绝。

### High-Level Technical Design

```mermaid
flowchart TB
  N[Neovim 确认框] --> D[Lua 动作检查]
  D --> M[cmux 定位和闪烁]
  D --> H[单个 Go Hub]
  H <--> C[现有 Claude 插件]
  H <--> P[Pi 扩展]
  H <--> O[OMP 扩展]
  H <--> X[通过验证的 Codex 通道]
```

```mermaid
sequenceDiagram
  participant A as 会话接收端
  participant H as Hub
  participant N as Neovim
  A->>H: 注册身份与动作
  H-->>A: 代次和短期凭据
  N->>H: 查询目标能力
  N->>H: 确认后提交请求
  H->>A: 复核身份后交付
  A->>A: 核对当前上下文并执行
  A-->>H: 动作结果
  H-->>N: 关联回执
```

```mermaid
stateDiagram-v2
  [*] --> Preview
  Preview --> Pending: 确认
  Pending --> Preview: 明确拒绝
  Pending --> Check: 仅受理或失联
  Check --> Preview: 人工核对后重新编辑
  Pending --> Done: 匹配动作完成事件
  Done --> [*]
```

**会话生命周期** 从注册到在线，续期保留同一目标。切换后旧绑定失效，新注册必须重选。Hub 重启后旧请求不恢复。

**Codex 决策表** 第一行优先拒绝。通过后分别判定填入与提交，完整提交和仅发送互斥。能力判定在确认前完成。

| 证据或设置 | 对用户开放的动作 |
|---|---|
| 无连续线程身份或正文只能经参数传递 | 仅诊断 |
| 填入通过 R4 且可回读 | 允许填入 |
| 提交通过 R4，具备匹配完成事件 | 允许完整提交 |
| 只能证明指定线程受理，满足 R5 和 R7 且无填入能力 | 仅发送 |
| 其余情况 | 保留复制与重选 |

### Performance and Alternatives

复用 Go，无需 Rust 重写。[已有测量](../acceptance/claude-receiver-performance.md)在 10 个模拟会话下，Go v2 的最大采样 RSS 为 14.14 MB，空闲 CPU 为单核 0.481%，填入和提交 P95 为 11.04 与 9.50 ms。Python v2 对应为 31.70 MB、0.517%、12.06 与 9.98 ms。Python v1 到 v2 的填入 P95 从 161.34 ms 降至 12.06 ms，协议调整的收益大于这轮语言切换。

数据来自单轮 30 秒空闲采样，控制端为 Python。没有 Rust 对照数据。优先测量外部进程查询、定时唤醒和会话清理。只有持续超预算且分析定位在 Go 运行时，才考虑同协议 Rust 对照实现。

### System-Wide Impact

旧 Python 进程持锁时，诊断提示用户切换后端并重启受管实例，禁止再起第二个服务或杀死未知进程。回退时撤销扩展密钥、停止新注册，恢复 Python 与原 Claude 配置。旧插件和旧状态文件无需重装或破坏性迁移。

---

## Implementation Units

### U1. Establish Codex capabilities

**目标与依赖** R2、R4–R7。无前置依赖。先验证真实终端，避免按猜测设计接收接口。

**文件** 更新 `docs/cmux-compatibility.md`、`tests/e2e/session_capabilities.lua`，新增 `tests/e2e/codex.md`。

**做法** 按 KTD3 对当前安装版及可取得的历史版本分别记录线程来源、正文通路、原窗口事件、草稿接口和回执。隔离测试目录只用虚构文本。

**测试与验收**

1. 两个同名线程中选第二个，确认原窗口唯一新增用户事件。另开服务写入历史而原窗口未收到时判失败。
2. Covers AE2. 同 PID 切换、恢复、分叉和退出各跑一次，检查旧目标失效。
3. 比较空闲、带草稿和审批中行为，检查正文是否进入进程参数。

每个动作产出可复现证据或阻塞原因。模拟接收器不能证明 TUI 可控。

### U2. Extend the Go Hub

**目标与依赖** R1、R4、R7–R8。依赖 U1 的能力分类，允许 Codex 全部阻塞。

**文件** 修改 `receiver/hub.go`、`receiver/main.go`、`receiver/hub_test.go`、`tests/integration/hub_contract.py` 和 `docs/claude-receiver-protocol.md`。

**做法** 按 KTD1、KTD2、KTD5 扩展状态查询与注册。先固定旧 Claude 的协议样本，再为 Go 增补多端用例。

**测试与验收**

1. Python 与 Go 跑同一批 Claude 样本，旧插件继续收发。
2. 不同 Agent 复用同名 ID、冒用另一端密钥或重放签名，验证正文不外流。
3. 长轮询期间注销、换会话或复用 PID，旧连接得不到正文。
4. 两个编辑器同时启动只出现一个 Hub，重复请求执行一次。

黑盒断言覆盖协议兼容与隔离，真实扩展身份由 U4 验证。

### U3. Route actions in Neovim

**目标与依赖** R1–R6。依赖 U2。

**文件** 修改 `lua/s2t/core/target.lua`、`lua/s2t/output/dispatch.lua`、`lua/s2t/output/receiver_manager.lua`、`lua/s2t/ui/fzf/targets.lua`、`lua/s2t/ui/nui/confirm.lua`、`tests/unit/target.lua`、`tests/unit/dispatch.lua`、`tests/integration/confirm.lua`。

**做法** 将现有两端发现与 Hub 已注册目标合并。按 KTD5 冻结选择时的身份，发送前重新查询，确认框区分受理与完成。

**测试与验收**

1. 跨页切换后返回并润色，只有临时选择的目标收到最终文本。
2. Covers AE3. 模拟仅受理、重复确认和迟到回执，保留正文且仅一次调用。
3. 旧 Hub、目标消失和功能关闭时分别检查诊断、零投递与本地快捷键。

Neovim 集成测试核对动作和焦点事件，屏幕闪烁由 U6 人工复核。

### U4. Add Pi and OMP extensions

**目标与依赖** R2–R4、R6–R8。依赖 U2、U3。

**文件** 新增 `receiver/extensions/shared.ts`、`receiver/extensions/pi.ts`、`receiver/extensions/omp.ts`、`tests/integration/agent_extensions.ts`。修改 `lua/s2t/commands.lua`、`lua/s2t/core/doctor.lua`。

**做法** 按 KTD2、KTD4 实现独立加载入口。沿用 `lua/s2t/core/claude_install.lua` 的安装检查思路，分别验证实际加载目录、版本和卸载。记录 OMP 19.7.0 与实施时取得的 Pi 版本。

**测试与验收**

1. Covers AE1. 两端分别验证多行、空行、反斜杠和斜杠开头文本，不能触发扩展命令。
2. 附件、弹窗、排队及子代理上下文均不得误写。
3. 热重载和切换后只保留一个有效轮询，卸载一端不影响另一端。
4. 提交调用后事件缺失或混入手动输入，不生成错误成功回执。

模拟上下文覆盖分支，真实客户端分别证明填入和提交。缺证据的动作单独禁用。

### U5. Connect verified Codex actions

**目标与依赖** R2、R4–R7。依赖 U1–U3。

**文件** 修改 `lua/s2t/output/codex.lua`、`lua/s2t/config/defaults.lua`、`lua/s2t/config/schema.lua`，新增 `tests/integration/codex_adapter.lua`。仅有合格通道时新增 `receiver/codex.go` 和 `receiver/codex_test.go`。

**做法** 用 U1 的分版本结论替代固定阻塞说明。若同服务连接可验证，Hub 使用结构化请求和关联事件。若无合格路径，只交付明确原因和负例，保持原有拒绝行为。

**测试与验收**

1. 未知版本或缺失线程映射时拒绝，检查无进程参数泄露。
2. Covers AE2. 二次确认期间改变线程，旧请求终止。
3. Covers AE3. 仅发送关闭、取消、Ctrl-S 和回执丢失均无额外投递。
4. 已验证的提交对照原线程用户事件，不能用命令退出码替代。

模拟器验证拒绝与回执分类，开放动作须能复现 U1 真机结果。

### U6. Verify rollout and resource use

**目标与依赖** R1–R8。依赖 U4、U5 的实际能力清单。

**文件** 扩展 `tests/bench/receiver.py`、`tests/e2e/voice.md`、`tests/integration/receiver_manager.lua`。更新 `README.md`、`README.zh.md`、`doc/s2t.txt`，新增 `docs/acceptance/multi-agent-receiver.md`。

**做法** 复用已有测量口径，分开报告 Hub 进程树、客户端扩展增量与语音服务耗时。文档给出每端安装、限制、诊断和回退方法。

**测试与验收**

1. 两个 Neovim 共享 Hub，关闭先启动者后另一个继续投递。
2. 对照纯 Claude 与混合负载，核对下方性能指标。
3. 回退 Python 后旧 Claude 可用，新能力明确停用。

自动采样说明资源成本，最终报告另附真机事件证据。

---

## Verification Contract

- **离线** 用 `tests/minimal_init.lua` 和 `tests/run.lua` 加载新增 Lua 用例。运行 receiver 模块 Go 测试、双后端协议样本及扩展测试。缺少运行时单列阻塞。
- **真机** 每端使用独立随机代号和同名对照会话。录音、编辑、预览、填入、提交分别留证。目标新增一次匹配用户消息，对照端零变化。模型回复另记，焦点保持在 Neovim。受限端只验已开放动作和其余动作的拒绝。
- **性能** 0、1、10 会话分别预热 60 秒，每秒采样 10 分钟，独立三轮。十会话包含纯 Claude 和已支持客户端混合组。每轮每种开放动作至少 100 次，从 Lua 请求到对应回执计时。仅受理单列，不能计入完成延迟。另做一小时反复开关，检查残留会话、文件描述符和 RSS 趋势。
- **预算** 沿用原十会话目标，每轮 Hub 最大采样 RSS ≤ 15,000,000 B，空闲 CPU ≤ 单核 0.5%，动作完成 P95 ≤ 100 ms。缺真机数据、资源持续增长或超预算时保留 Python 默认值。更换默认后端另行决定。

---

## Definition of Done

- U1、U5 给出 Codex 逐版本结论。若全部阻塞，记录上游缺口，明确注明 Codex 投递尚未交付。
- U2、U3 的隔离、兼容与恢复用例通过。错投、重复、误报成功、丢稿或正文泄露均阻止发布相关通道。
- U4 分别提交 Pi、OMP 的真实动作证据。缺少任一完整动作时该端标为部分支持，不能宣布完整适配。
- U6 提交脱敏数据、版本、复现条件和回退结果。清理废弃实验代码、临时凭据和调试输出。
