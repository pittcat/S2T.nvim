---
title: 普通 SSH 终端的 Agent 语音投递与远端状态修复 - Plan
type: feat
date: 2026-12-28
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-plan-bootstrap
execution: code
---

# 普通 SSH 终端的 Agent 语音投递与远端状态修复 - Plan

## Goal Capsule

- **目标** 用户在右侧 SSH 登录后直接启动 Claude、Pi 或 OMP，在左侧 Neovim 选中该会话，录音后能把转写填入或提交给它。
- **实现** Go Hub 验证终端身份，沿用 SSH helper、接收插件和 Neovim 标签页绑定。
- **依据** 已确认的用户工作流与 R1–R7 定义验收范围。部署遵守 `AGENTS.md` 和 `CLAUDE.md`。早期 tmux 计划仅用于兼容性参考。
- **交付** 一个 PR 范围，按 U1–U6 分步验证。执行者负责开发、测试、本机安装与复核。按授权安排远端更新和发布，不自行创建分支或操作用户会话。
- **停止条件** 无法证明目标身份时拒绝发送。投递结果不确定时停止重试。若完成验收需要中断真实 Agent，保留会话并报告未验项。

---

## Product Contract

### Summary

用户保留现有左右分屏。安装好接收端后，普通 SSH 登录启动的 Agent 和远端 tmux 中的 Agent 都可在 `:S2TTarget` 中选择。目标详情显示对应主机上的真实接收状态。

### Problem Frame

本地 `ssh` session 的 `ubuntu` window 中，左侧是 Neovim，右侧是 SSH 客户端。右侧终端中的 Agent 在远端有自己的伪终端，当前选择器只发现带 tmux pane 的远端会话。已有远端 tmux 目标也出现过另一种错误：同一会话、同一代次在远端 Hub 已连接，详情却使用本地 Hub 得出 `session_not_registered`。两者要分开复现，不能用缓存的“已连接”掩盖真实掉线。

### Requirements

- R1 现有 `output.tmux.hosts` 配置继续生效。远端即使没有安装或启动 tmux，普通交互式 SSH 中已注册的 Claude、Pi、OMP 都可被发现。用户无需另开会话。
- R2 明确展示主机、Agent、终端类型、TTY 或 tmux 位置及会话短标识。用户手动选择，按标签页绑定。多个同名、同目录实例可区分。
- R3 根据接收器声明的动作开放填入和提交。只通过已认证的接收器投递。填入保留在输入框，提交只产生一条消息。
- R4 SSH 断线、进程替换、终端号复用或注册代次变化后，旧绑定不得投给新实例。提示重选或重新检查。对未知结果保留现有锁。
- R5 目标详情、预览和发送前检查使用同一主机、同一目标的最新状态。明确区分离线、未注册、身份过期、版本不支持和无屏幕预览。
- R6 保留本地 cmux、tmux 与远端 tmux 行为。插件与 Skill 均不得自动创建 session、window、pane，接管终端、清空草稿或自动确认信任提示。
- R7 仓库 Skill 的 doctor、setup、verify 全部支持两种远端位置。用户能从诊断结果区分配置问题、接收器未加载、版本不匹配与实际断线。

### Scope Boundaries

首个验收环境为现有 Linux NUC 和本地 Neovim。其他远端平台仅在 Go 能验证终端身份时声明能力。保留已有平台的 tmux 路径。不增加键盘注入、任意终端写入、自动猜测相邻 pane、无交互 SSH 管道投递或用户会话迁移。

---

## Planning Contract

### Key Technical Decisions

- KTD1 Go 为身份和投递授权的唯一权威。沿用现有 Go Hub、签名注册、进程校验与回执。Python 保留协议适配，Lua 管理交互，JS/TS 仅适配接收器。覆盖 R1、R3、R4。（session-settled: user-directed — 核心开发使用 Go，避免在 Python helper 再实现一套身份规则。）
- KTD2 保持 `source=ssh`，以 `location.type=ssh_tty` 和增量能力 `ssh_tty_v1` 区分普通终端。显式位置分支优先，已有 tmux/cmux 身份不得降级成裸 TTY。一个 Agent 只返回一个目标。覆盖 R1、R2、R6。（session-settled: user-approved — 同期支持三类 Agent，保留既有 tmux 工作流。）
- KTD3 目标身份由主机配置键、远端实例标识、位置类型、Hub 核验的位置标识、Agent、会话 ID、注册代次组成。TTY 路径只用于展示和辅助核验。新位置标识由 Go 按已验证的进程与终端生命周期生成，跨刷新稳定，替换后变化。绝不以 IP、目录、名称或 TTY 单独匹配。覆盖 R2–R4。
- KTD4 查询与投递分开。详情按来源查询，SSH 只读状态路径不得隐式启动 Hub，离线时显示未知及具体原因。普通 SSH 无通用屏幕读取能力，显示元数据和可用动作即可。覆盖 R5。
- KTD5 不创建或接管任何用户终端。通过既有接收器通道发送，Skill 复用现有目标。覆盖 R6、R7。（session-settled: user-directed — 用户保留当前左右分屏，拒绝另建 session。）

### High-Level Technical Design

普通 SSH 中的 Agent → 签名注册 → Go Hub 校验身份并公布可用动作。Neovim → 独立 SSH 连接 → 远端 helper → 同一 Hub 查询或投递 → Agent 回执。两条 SSH 连接的客户端端口不同，管理连接的 TTY 不能代表 Agent。

位置结构包含类型、规范化 TTY 名和 Hub 签发的位置标识。进程启动时间、设备身份、控制终端与登录上下文等原始证据留在 Go 内部。对外沿用现有会话、代次、请求 ID、动作和回执字段。旧端缺少能力时仍可列出 tmux，明确指出升级缺口。新位置不得伪造 pane ID 或借用 cmux surface。

### Implementation Units

#### U1 修复 SSH 详情误报并建立回归用例

- **依赖** 无。覆盖 R5、R6。
- **文件** `lua/s2t/ui/fzf/targets.lua`、`lua/s2t/core/target.lua`、`lua/s2t/output/ssh.lua`、`scripts/s2t-remote.py`、`tests/integration/ssh.lua`。
- 在 `M.info`、`info_report` 分流。SSH 从远端按完整绑定刷新，避免再次用本机 `receiver_manager.inspect` 分类。检查现有 preview 是否启动 Hub，必要时增加只读状态操作，直接探测在运行的 Hub。旧 helper 无此能力时说明无法核实。远端未返回 Hub 元数据就省略该行。
- 对刷新结果校验标签页、绑定版本与请求顺序。标签、动作、状态和建议来自同一次有效响应。迟到响应不得覆盖重绑结果。
- **验证** 本地未注册、远端已连接及相反场景，远端超时、真实未注册、重绑竞态、本地目标回归。断言 SSH 详情不触发本机检查、远端安装或启动。

#### U2 在 Go Hub 中实现 SSH TTY 注册与存活校验

- **依赖** 无。覆盖 R1、R3、R4、R6。
- **文件** `receiver/hub.go`、`receiver/hub_test.go`、新增 `receiver/ssh_tty_linux.go` 及其他平台的能力适配文件。
- 先用三类 Agent 的真实注册样本确认 Hub 验证到的 PID、控制终端与 SSH 登录上下文。覆盖 Claude 插件宿主、Pi 和 OMP，记录脱敏样本。若宿主没有直接 TTY，沿可信进程关系验证实际 Agent。无法建立关联则返回明确阻断原因，禁止只信环境变量。
- 在两条注册入口复用同一位置判定。核验同用户、PID 与启动时间、控制终端设备、SSH 登录来源及前台进程组。区分暂时退到后台和进程已消失。普通本地 shell、无 PTY、伪造或残缺的 tmux 声明均不能误入新路径。
- 扩展当前 `isTmuxLocation` 相关的注册、位置索引、存活检查、状态输出、投递匹配与排队后交付检查。进程替换使旧身份失效。短暂无法核实时暂停投递，恢复后只允许同一身份。避免在全局锁内进行慢速系统探测。
- **验证** Go 表驱动测试覆盖终端号及 PID 复用、同主机并发、登录断开、后台进程、重复注册、Hub 重启及排队期间换人。Linux 真实 PTY 验证与非 Linux 构建均通过。

#### U3 接收端与 SSH helper 支持两种位置

- **依赖** U2。覆盖 R1–R5。
- **文件** `lua/s2t/output/claude_plugin/hooks/receiver.js`、`receiver/extensions/shared.ts`、`scripts/s2t-remote.py`、`tests/integration/remote_helper.py`。
- 核对两类注册请求的宿主环境和能力协商。保留旧位置优先级，仅在需要时发送普通 SSH 提示。接收端继续使用原生填入、提交和回执。远端生命周期已调用 `scripts/install-receiver-plugins.py`，沿用该入口验证三类接收器的安装清单、所有权与密钥复用。覆盖仅安装 Pi 或 OMP、没有 Claude CLI 的主机，避免无关客户端缺失阻断安装。
- 将 `handle_list` 的 tmux 拓扑错误限制在 tmux 分支。普通 SSH 从 Hub 已核验的活动会话构建，按位置能力独立分类。混合主机保留可用目标并报告局部错误。
- 按位置分派 `verify_target`、preview、prepare 和发送前复核。TTY 路径绕开 pane 查找和 capture。沿用请求关联、身份复核及未知结果处理。旧 Hub 或 helper 的不支持需可诊断。
- **验证** 无 tmux 可执行文件、无 server、陈旧 socket、混合目标、失效代次、只支持单一动作、准备与发送间断线。用测试替身断言普通 TTY 发送不依赖 tmux。

#### U4 Neovim 选择、绑定、投递与状态展示

- **依赖** U1、U3。覆盖 R1–R6。
- **文件** `lua/s2t/core/target.lua`、`lua/s2t/output/ssh.lua`、`lua/s2t/output/dispatch.lua`、`lua/s2t/ui/fzf/targets.lua`、`lua/s2t/ui/nui/confirm.lua`、`tests/unit/target.lua`、`tests/unit/dispatch.lua`、`tests/integration/ssh.lua`。
- 统一位置校验、身份比较、去重、快照授权和未知锁键。逐项去除 SSH 路径强制要求 tmux 字段的条件。新类型限定在已配置 SSH 主机，保留本地校验。
- 选择器显示如 `Nuc · SSH · pts/2 · Claude · aab4fad9`。刷新与确认界面按能力展示动作，无预览不能当作会话丢失。明确提示重新选择、检查接收端或升级对应组件。
- **验证** 两个相同工作目录、不同终端的 Agent 分别绑定到两个标签页。验证 Ctrl-S 和 Enter 只影响对应目标。伪造位置、失效快照、超时及未知回执均不得自动重发。旧 cmux、tmux 用例保持通过。

#### U5 同步 Skill、探测脚本和用户文档

- **依赖** U1–U4。覆盖 R5–R7。
- **文件** `skills/s2t-remote-target/SKILL.md`、同目录 `references/pitfalls.md`、`references/neovim-snippets.md`、`scripts/probe_remote.py`，以及 `skills/tests/test_probe_remote.py`、`skills/README.md`、`README.md`、`docs/acceptance/tmux-targets.md`。保留仓库中正在编辑的 Skill 和安装器改动。
- **doctor** 只读检查本地配置和运行时、远端能力与脱敏会话。支持 Claude、Pi、OMP。将缺少 tmux 改为只影响 tmux 路径，区分普通 SSH 已注册、未注册和版本不支持。禁止输出密钥、进程参数原文或终端正文。
- **setup** 默认发现并复用已运行的 Agent。没有目标时给出当前 SSH 中启动或加载接收器的指引。多个候选需明确选择。删除自动创建、附着、重启、发送按键及确认信任的流程。保留严格 SSH 校验与全量合并 hosts。
- **verify** 使用已确认的目标与请求 ID。独立证据来自经核实的本地 SSH pane 或人工观察。无法确认输入框为空时跳过写入。仅获授权才提交，未知结果不重试。更新示例，避免把控制连接、远端 tmux 和本地 pane 当成同一身份。
- **验证** 用脱敏 fixture 覆盖三类 Agent、混合与旧版本、空结果、多个候选、缺少屏幕证据。检查所有示例和测试均显式选择 tmux socket，子进程移除继承的 tmux 环境。

#### U6 兼容性、部署与端到端验收

- **依赖** U1–U5。覆盖 R1–R7。
- **文件** `scripts/build-receiver-hub.sh`、`scripts/install-receiver-plugins.sh`、`skills/install.sh`、`docs/acceptance/tmux-targets.md`。核对版本、模板摘要和升级说明。
- 运行 Go 单测与竞态检查、项目 Lua、Python、JS/TS 相关测试及安装器校验。按仓库要求先执行 `./scripts/build-receiver-hub.sh`，再执行 `./scripts/install-receiver-plugins.sh` 和对应 `--verify-only`。保留已有所有权标记和凭据，拒绝覆盖非自有目录。
- Skill 先执行 `PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s skills/tests`，再执行 `./skills/install.sh`、`./skills/install.sh --verify-only`。检查实际安装副本与仓库源文件一致。
- 远端安装流程会调用 `_stop_managed_hub`。Skill 先只读检查运行版本、能力与活动会话，已满足要求就跳过安装。需要升级且 Hub 正在服务用户时，保留现场，在独立验收环境验证升级与回滚。仅在授权维护窗口更新使用中的主机。
- 在获授权的 Linux 验收环境通过现有远端安装流程更新匹配架构的 Go Hub、helper 和插件。分别记录磁盘版本、运行中 Hub 的能力、三类 Agent 的实际注册与重启要求。新二进制已落盘但旧进程仍在运行时，诊断应明确提示版本未生效。
- tmux 回归测试仅使用显式隔离 socket 和测试环境，禁止连接用户默认 server 进行写操作。普通 SSH 验收在无远端 tmux 的环境完成。

---

## Verification

| 场景 | 操作 | 通过标准 |
|---|---|---|
| 普通 SSH | 三类 Agent 分别选择、填入、授权提交 | 唯一标记只进入所选输入框，提交只出现一次，回执 ID 一致 |
| 多终端 | 同主机两个 Agent 交替发送 | 另一端内容保持不变，未新建窗口或会话 |
| 双路径 | 同时存在 TTY 与 tmux | 各自只出现一次，tmux 失效后 TTY 仍可用 |
| 状态误报 | 令本地与远端 Hub 状态相反 | 详情与远端真实状态一致，不显示本地端口 |
| 重连与替换 | 断开再登录并复用同一 TTY | 旧绑定拒绝投递，重选后恢复 |
| 结果未知 | 发送后中断回执 | 保留未知锁，无自动重试，其他目标不受影响 |
| 混合版本 | 新旧客户端、helper、Hub 交叉组合 | 旧目标可用，新能力缺失有明确提示 |
| Skill | 依次检查 doctor、setup、verify | 无隐式写入、创建会话或草稿覆盖，证据不足标为未验证 |

### Rollout and Recovery

先核对 Go Hub 与接收器注册，再验证 helper，最后开放选择器与 Skill。若新路径出现身份错误，停止 TTY 投递，恢复上一组匹配版本并保留配置和密钥。旧 TTY 绑定失效后由用户重选。不得自动改投 tmux。记录已完成与未完成的实机验收，避免把“可发现”当作“已送达”。

