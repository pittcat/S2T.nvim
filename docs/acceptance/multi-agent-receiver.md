# S2T.nvim 多端接收端 Hub 验收报告（U1–U6）

日期：2026-12-19。基线：`HEAD 9651fcc + 多端工作树`。范围：按
`docs/plans/2026-12-19-0015-feat-multi-agent-receiver-hub-plan.md` 执行 U1–U6，优先验证
Codex，保留 Claude Code 路径，交付 Pi/OMP 多端接收。未实测、跳过或仅模拟的项目均在下方
单独标注，不计入通过。

## 环境与版本

| 项 | 值 |
|---|---|
| 平台 | macOS Darwin 24.6.0 (arm64) |
| Neovim / Go / Python | 0.13.0 / 1.26.1 / 3.14.7 |
| Node / Bun | 24.22.1 / 1.3.10 |
| cmux | 0.62.2 (77) |
| Claude Code | 2.1.352（用户级安装版本；本轮真机复跑因缺少 `ANTHROPIC_BASE_URL` / `ANTHROPIC_API_KEY` 跳过） |
| Pi | 0.73.1（实施时通过临时 npm 安装取得，仅用于隔离真机测试） |
| OMP | 19.7.0（`~/.local/bin/omp`） |
| Codex CLI | 0.179.0（主测）；0.177.4（历史阻塞记录）；0.160.0（命令/协议 schema 对照） |

## 逐端结论

| 客户端 | 交付通道 | 本轮结果 | 证据与限制 |
|---|---|---|---|
| Claude Code 2.1.352 | 原 v2 插件 + loopback Hub（Python 默认 / Go 可选） | **兼容回归通过；本轮真机 TUI 未复跑** | Python/Go 同一批 Claude 协议样本、旧插件兼容、生命周期/切换/回退套件通过；`claude_install.py --real-only` 检测缺少 Anthropic 环境并输出 SKIP（该 SKIP 不计通过）；历史真机矩阵见 `20261217-011917/report.md` 与 `docs/acceptance/claude-receiver-performance.md` |
| Codex CLI 0.179.0 | 无（U1 证据不支持安全投递） | **支持已放弃，不交付投递** | 隔离 `CODEX_HOME` 真实 TUI + 专用 app-server 复测：`turn/start` / `thread/queue/add` 能把轮次带到原窗口，但 composer 有草稿时仍开新轮次；`codex queue --message` 正文进入进程 argv、仅返回排队 ID；协议无 composer/draft 方法；同 PID 切换线程可向隐藏旧线程投递；hooks `SessionStart` 仅启动一次。0.160.0 schema 167 方法无 composer；0.177.4 沿用历史记录。详见 `tests/e2e/codex.md`。用户已决定放弃 Codex 支持，不计划仅发送模式 |
| Pi 0.73.1 | Go Hub `multi_agent_v1` + 用户级扩展（`~/.pi/agent/extensions/s2t-receiver`） | **填入/提交真机动作通过 + 合成 TTS 音源完整管线通过** | 真实 TUI + Neovim dispatch：安装、注册 `fill,submit`、多行/中文/字面 `\n`/斜杠/空行填入回读 `filled`、重复填入 `draft_present`、真实草稿提交拒绝、新会话提交 `submitted` 匹配可见用户消息与模型回复、运行中卸载撤销且不重注册、密钥移除。另执行 `tests/e2e/voice_agents.py`：`:S2TRecord` 隔离录音命令写入合成 TTS WAV → 真实豆包 ASR → 真实 Neovim TUI 确认窗 → Ctrl-S/Enter → 真实 TUI/回执；target/control 零误投、焦点不变；**物理麦克风采集未执行** |
| OMP 19.7.0 | 同上（`~/.omp/agent/extensions/s2t-receiver`） | **填入/提交真机动作通过 + 合成 TTS 音源完整管线通过** | 与 Pi 同样的真实 TUI + Neovim dispatch 动作证据全部 PASS；`voice_agents.py` 的合成 TTS 音源 + 真实豆包 ASR + Neovim 确认窗 + 填入/提交/回执、target/control 零误投、焦点不变全部 PASS；**物理麦克风采集未执行** |

## U1 / U5：Codex 分版本能力结论

证据文件 `tests/e2e/codex.md` 记录 0.179.0 的隔离 `CODEX_HOME`、独立 tmux socket 与专用
`codex app-server` 实验过程、原始观测（已脱敏）和复现步骤；`docs/cmux-compatibility.md` 已
更新按版本阻塞表。适配器（`lua/s2t/output/codex.lua`）固定 `probed_version = "0.179.0"`，
`version_capabilities()` 对已验证版本全部返回 `unsupported_channel`，对未知版本返回
`version_unverified`，对缺失线程映射返回 `missing_thread_mapping`；`request()` 对 fill/submit
与 send-only 选项均明确拒绝且不启动任何进程、不回显正文。`tests/integration/codex_adapter.lua`
与 `tests/e2e/session_capabilities.lua` 覆盖这些负例、无 `queue` 调用和无正文泄露。

## U2 / U3 / U4：离线与真机行为证据

### 离线回归（最后一次代码修改后运行）

```sh
nvim --headless -u tests/minimal_init.lua -l tests/run.lua
```

全部 PASS（exit 0）：

- `tests/e2e/session_capabilities.lua`：模拟 fill/submit + 6 类状态变化；Codex 0.179.0 阻塞
  决策表与未知版本/缺失映射拒绝；cmux 只读探测未设置环境，显示 SKIP。
- `tests/unit/target.lua`：目标绑定/跨页切换/身份冻结/合并 Pi/OMP 目标/旧 Hub 拒绝/生成代次
  复核与诊断就绪状态。
- `tests/unit/dispatch.lua`：文本校验、幂等/并发防重、接受与未知锁定、矛盾回执拒绝、授权撤销。
- `tests/integration/receiver.lua`、`claude_adapter.lua`、`receiver_manager.lua`、`confirm.lua`：
  协议/适配器/生命周期/回退/确认窗 AE1–AE3、焦点/可见性/闪烁失败、取消与迟到回调。
- `tests/integration/codex_adapter.lua`、`tests/integration/agent_extensions.lua`。
- `tests/e2e/cmux.lua` 离线套件；真机 cmux 探测 SKIP。
- 外部套件：`tests/integration/hub_contract.py`（Python 与 Go 两后端同一批向量的
  `claude_only_capabilities` 与 Go `multi_agent_protocol_and_isolation` 等全部通过）、
  `tests/integration/plugin_js.py`、`tests/integration/agent_extensions.ts`（Bun）、
  `tests/e2e/claude_install.py --skip-real`、`go test -race ./...`（receiver 模块通过）。

### Pi / OMP 真实 TUI 端到端（经 Neovim dispatch）

复现命令（Pi 0.73.1 需先在本机准备可执行的 `pi`，脚本接受任意 `--pi-cli`）：

```sh
python3 tests/e2e/agent_extensions.py \
  --pi-cli /path/to/pi --omp-cli /usr/local/bin/omp
```

脚本为每个客户端建立隔离的 agent 配置目录、空工作目录、唯一 `CMUX_SURFACE_ID` /
`CMUX_WORKSPACE_ID`、私有临时状态文件与独立 Go Hub；模型调用仅发送合成标记文本，清理后不保留
临时目录。最后一次运行（exit 0）观测：

- Pi 0.73.1：`install`（client=0.73.1，目录 `0700`/文件 `0600`，无控制/Bootstrap 密钥）→
  真实 TUI 自动发现扩展并注册 `actions=['fill','submit']` → Neovim dispatch `fill`
  回执 `filled, definite=true`，屏幕可见 `S2T-FILL-pi-...`、`第二行`、字面 `\n`、`/slash`、
  空行 → 二次 fill 回执 `draft_present, definite=true`，原稿保留且拒绝文本不可见 →
  已有真实草稿时 submit 回执 `draft_present`，原稿保留、无被阻止文本/新轮次 →
  新会话 submit 回执 `submitted, definite=true`，可见用户消息 `S2T-SUBMIT-pi-...` 一次，
  模型回复 `OK` 出现 → 运行中执行 Lua uninstall：Hub 会话消失、等待后不重新注册、
  安装目录和状态文件中的该 agent 密钥移除、控制/另一 agent 密钥不变。
- OMP 19.7.0：同一流程全部 PASS（安装 client=19.7.0；`submitted` 可见一次、模型 `OK`
  出现；uninstall 后无重新注册、密钥移除）。

### 完整语音管线（Pi/OMP，合成 TTS 音源）

新增 `tests/e2e/voice_agents.py`，每个客户端/动作在独立 cmux 测试工作区（3 个表面：Neovim、
target、control；结束后恢复原工作区并关闭）运行：

```sh
python3 tests/e2e/voice_agents.py --agents omp pi \
  --pi-cli /path/to/pi --omp-cli /usr/local/bin/omp --actions fill submit
```

- 通过 `say -v Tingting` 生成带随机 4 位代号的合成 TTS 音频；隔离 Neovim 配置的
  `audio.record_command` 将 WAV 写入本次 `:S2TRecord` 录音路径；随后调用**真实豆包 ASR**，
  写入隔离 `history.json` 并在真实 Neovim TUI 中打开确认浮窗。
- 目标/对照为同客户端、同配置的两个真实 TUI；确认前等待 ≥3s，断言双方屏幕（忽略动态
  Tip/更新通知后）未出现代号且保持基线，cmux 焦点未变化。
- 在真实 Neovim 确认窗按 Ctrl-S（fill）或 Enter（submit），经真实 Go Hub
  扩展协议得到 `filled`/`submitted, definite=true`；目标 TUI 显示最终 ASR 文本，对照 TUI
  保持基线；模型回复另记。最终实跑证据：OMP fill/submit 与 Pi fill/submit 全部 PASS
  （fill `receipt=filled`；submit `receipt=submitted` 且 `model_reply_seen=true`；
  `control_unchanged=true`、`focus_unchanged=true`）。
- **边界**：录音命令使用合成 WAV，不是物理麦克风采集；真实麦克风/物理音频回环未在本轮执行，
  不把该部分标为通过。

限制：上述 Pi/OMP 证据覆盖真实 TUI 填入/提交、草稿/忙碌拒绝路径、卸载撤销、Neovim
`dispatch.request` 到回执，以及上述合成 TTS 音源经真实豆包 ASR 到确认窗/回执的完整管线；
**没有**执行物理麦克风录音或物理音频回环，不能把该项计为通过。真实 Claude TUI 本轮因缺少
Anthropic 环境而未复跑。

### U6 生命周期/回退验证

`receiver_manager.lua` 集成套件覆盖 Python ↔ Go 切换、切换期间新请求明确失败、Go 不可用时
回退 Python 并报告原因、手动外部 Hub 不被接管/杀死、多个编辑器共享单实例；状态文件权限
`0600`/目录 `0700`、信任校验与符号链接拒绝在 Go/Python 协议套件中通过。回退 Python 后
`multi_agent_v1` 能力消失，Lua 仅保留 Claude 能力，Pi/OMP 目标被标记为
`hub_multi_agent_unsupported` 并拒绝发送。

## 红队审查与对抗测试（隔离测试会话）

独立只读安全审查 + 本轮对抗测试发现并修复以下问题（每项均补回归测试并重跑）：

| 编号 | 发现/复现 | 修复与回归 |
|---|---|---|
| P1-1 | drain 最终结算向控制端返回确定失败 `hub_draining` 后，仍保留 `s.Pending/p.Text`；随后到达的 poll 可能拿到正文并实际发送 | `beginDrain`/注销在持锁下清空 `Pending` 与正文；poll 在任何交付分支前检查 `Draining`；新增 Go 测试 `TestDrainUndeliveredPendingCannotBeDeliveredLater` |
| P1-2 | 标签页清除/关闭时，若请求正等待 `ensure_ready`，适配器回调仍会发 `/request` | dispatch 暴露活动请求检查并在清除时立即置非活动；Claude 适配器在发送前后复核请求活动性与远端授权；新增 `claude_adapter` 回归测试（无 `/request` 发出） |
| P1-3 | 扩展状态 guard 在 API 抛错/缺失时 fail-open，可能覆盖草稿或向忙碌/弹窗目标提交 | 核心 `isIdle`/`hasPendingMessages` 缺失、抛错或非布尔一律拒绝；弹窗/审批/附件访问器抛错返回未知并拒绝；空草稿附件未知拒绝；新增 TS 测试覆盖缺失核心 API、抛错附件/弹窗/审批和提交路径 |
| P1-4 | macOS 上 Lua Claude/Codex 发现和 Python Hub 仍用 `ps eww`，无法读取进程环境 | Lua 与 Python Hub 改为 macOS 使用 `ps -E -ww`，Linux 保留 `eww`；新增命令参数回归断言（Go 侧已有 `TestPSEnvIdentityReadsCurrentProcess`） |
| P2-5 | OMP 默认扩展目录复用 `PI_CODING_AGENT_DIR` 时可能与 Pi 同名目录冲突 | 核实 OMP 19.7.0 自身也遵循该环境变量；无环境覆盖时默认目录分别验证为 `~/.pi/agent/extensions` 与 `~/.omp/agent/extensions`，并在代码注释/文档说明共享环境覆盖时用 `pi_dir`/`omp_dir` 显式隔离；新增默认目录测试 |
| P2-6 | `enable_agent` 轮换密钥后旧会话仍可 poll/接收 | 检测旧/新密钥变化后撤销该 agent 全部存活会话及未投递 pending；`hub_contract.py` 新增旋转期间 pending 取消、旧凭据 401、会话消失断言 |
| P2-7 | 本地 cmux 关闭时执行卸载会跳过 Hub 撤销，而其他编辑器的 Hub 仍在运行 | 卸载改为直接向已配置状态文件 URL 发送签名的 `/control/revoke_agent`（不启动服务、不发控制 token 明文），仅在确实不可达/非 Go Hub 时跳过；新增禁用配置卸载仍调用撤销的测试，真实 e2e 卸载路径复测通过 |
| P2-8 | `ok=false,status=filled/submitted` 的冲突回执在 Hub/Lua 被当作成功 | Hub `canonicalResponse` 将矛盾回执归一为 failed/unknown；Lua 成功判定要求 `ok ~= false` 且非 failed/unknown；新增 Go/Lua 回归测试 |
| P2-9 | `readiness_for_target` 忽略目标 generation，旧代次诊断仍显示可发送 | 匹配会话在分类前校验 generation（并覆盖 dead/stale 会话）返回 `identity_stale/generation_changed`；新增 target/readiness 单元测试（含不同 agent、live=false 场景） |
| P2-10 | 扩展长轮询返回后仍使用轮询前捕获的旧 ctx，可能向旧上下文写入 | 交付动作前重新读取 `activeCtx`，上下文/会话变化触发 `identity_invalid` 拒绝；新增 TS 测试（轮询期间切 ctx 后不写入） |
| P2-11 | 并发 `setup-agent` 读改写状态文件可能丢另一 agent 密钥 | 复用 `.init.lock` flock 串行化读改写；`hub_contract.py` 并发运行 Pi/OMP 两个 `setup-agent` 验证两者密钥都保留且 Claude 密钥不变 |
| P2-12 | Doctor 同一 agent 多会话时沿用上一个会话动作 | 改为跨会话动作并集并统计无可用动作会话数，输出明确提示；新增含空动作会话的 Doctor 测试 |
| P2-17（真实语音管线新发现） | Pi 0.73.1 `ctx.ui.setEditorText()` 在空闲 TUI 不请求重绘，扩展回执 `filled` 但屏幕草稿不可见（旧测试因在启动阶段立即填入而掩盖） | 扩展在回读确认后用空操作 `setStatus` 触发 TUI 重绘并清除临时状态（无持久 footer 残留）；TS 测试断言重绘调用；真实 `voice_agents.py` Pi fill/submit 验证目标屏幕可见 |

**最后一轮复审**（修复后再次独立只读复审）：无 P0/P1；发现 4 项 P2 并已全部修复——
(1) readiness 的 generation 回退引用了未定义局部变量且 dead/stale 分支不可达，已重构匹配/分类并补不同 agent+generation、live=false 测试；
(2) agent 密钥轮换在 `verifySigned` 与注册最终加锁间存在 TOCTOU，`authInfo` 现携带验证时的安装密钥并在最终锁内复核（新增 `TestRegisterAgentRejectsSecretRotatedAfterAuth`）；
(3) 卸载直接撤销把 timeout/read_failed 等不确定传输错误误当 `hub_unavailable`，现在只有 `connect_failed` 才允许离线移除，其余返回 `revocation_unconfirmed` 保留文件并补测试；
(4) 共享 `PI_CODING_AGENT_DIR` 下 Pi/OMP 默认目录仍冲突，现要求配置显式不同的 `pi_dir`/`omp_dir` 否则返回 `shared_agent_dir_requires_config`，并补环境变量生效场景测试。
修复后再次运行完整离线套件（`nvim --headless -u tests/minimal_init.lua -l tests/run.lua`，exit 0）以及真实 Pi/OMP e2e（exit 0），两项均全部通过。

本轮遗留风险/未覆盖项（不折算通过）：

- 同用户可信扩展模型下，Hub 无法隔离同进程恶意代码；Pi/OMP 改写进程标题后，其 cmux
  surface/workspace 依赖签名扩展上报，仅在 `ps` 观测到环境时做一致性拒绝；已增加
  `EnvObserved` 使“注册时曾观测”的全量复核不能以隐藏环境绕过。
- 真实 Pi/OMP 上下文没有暴露附件/弹窗查询 API（探针实测仅有 `ui.getEditorText/setEditorText`、
  `isIdle`、`hasPendingMessages`；OMP 另有 `getPendingToolApprovals`），因此扩展对未暴露的
  out-of-band 状态只能按“缺失 API 视为无该能力”处理；已对存在的 API 抛错/非布尔/缺失核心
  API 全部 fail-closed。若上游后续公开这些 API，应补充真实拒绝用例。
- 轮次完成了合成 TTS 音源经真实豆包 ASR、真实 Neovim TUI 确认窗、真实 cmux 工作区/焦点
  检查到 Pi/OMP 填入/提交的端到端证据；**物理麦克风采集/物理音频回环未执行**，该子项不标通过。
  UI 真实 cmux 闪烁/焦点帧人工复核沿用既有报告（本轮另有真实工作区 target/control 零误投与焦点
  不变断言）。

## U6 性能与多会话压力测试

**口径声明**：本轮主测量为缩放采样（预热 5s、空闲采样 20s、每动作 100 次、3 轮，Go Hub，
控制端 Python）；未执行验收契约中的 60s 预热/600s 采样/3 轮全量，也未执行完整 1 小时反复开关。
因此不把预算项标为完整通过，默认后端继续保留 Python；Go 仍为显式可选后端。脱敏数据保存在
`docs/acceptance/20261219-multi-agent-bench.json`，复现命令：

```sh
scripts/build-receiver-hub.sh   # 或 (cd receiver && go build -o /tmp/s2t-receiver-hub-bench .)
python3 tests/bench/receiver.py --backend go --go-binary /tmp/s2t-receiver-hub-bench \
  --sessions 0 1 10 --warmup-s 5 --duration-s 20 --deliveries 100 --rounds 3 \
  --out /tmp/s2t-bench-pure.json
python3 tests/bench/receiver.py --backend go --go-binary /tmp/s2t-receiver-hub-bench \
  --sessions 0 1 10 --mixed --warmup-s 5 --duration-s 20 --deliveries 100 --rounds 3 \
  --out /tmp/s2t-bench-mixed.json
```

混合组 10 会话 = 6 Claude（夹具）+ 2 Pi + 2 OMP（真实 OS 进程夹具，使用各自安装密钥注册/
长轮询/回执）；每动作每轮 100 次完成请求，所有轮次 `losses=0`；仅 `filled/submitted` 计入
完成延迟，`accepted` 不计。

| 组 | 会话数 | 轮次 | Hub RSS 最大 (B) | 空闲 CPU 最大 (%) | fill P95 范围 (ms) | submit P95 范围 (ms) | 完成/错误 |
|---|---:|---:|---:|---:|---:|---:|---:|
| 纯 Claude | 0 | 3 | 9,568,256 | 0.0000 | - | - | - |
| 纯 Claude | 1 | 3 | 10,846,208 | 0.0967 | 9.665–11.032 | 9.711–10.701 | 300/300, 0 |
| 纯 Claude | 10 | 3 | 15,761,408 | 0.4829 | 10.154–10.925 | 10.348–10.949 | 300/300, 0 |
| 混合 6C+2Pi+2OMP | 0 | 3 | 9,699,328 | 0.0000 | - | - | - |
| 混合 6C+2Pi+2OMP | 1 | 3 | 11,370,496 | 0.0485 | 9.730–10.284 | 10.250–10.868 | 300/300, 0 |
| 混合 6C+2Pi+2OMP | 10 | 3 | 16,072,704 | 0.3876 | 12.528–12.927 | 12.536–13.025 | 300/300, 0 |

- **预算对照**：动作完成 P95 远低于 100 ms（最大 13.025 ms）；空闲 CPU 最大 0.4829% 在
  0.5% 预算内；**10 会话 Hub 最大采样 RSS 超出 15,000,000 B**（纯 Claude 15,761,408 B，
  混合 16,072,704 B）。按计划“超预算时保留 Python 默认值”，不切换默认后端。
- 混合组分端 P95（三轮最大）：Claude fill 9.948 / submit 10.572 ms；Pi fill 14.881 /
  submit 14.734 ms；OMP fill 13.702 / submit 13.011 ms。
- 最终代码（最后复审/加固修复后重新构建）另做 1 轮 10s / 100 次/动作 smoke：纯 Claude 10 会话
  RSS 最大 16,089,088 B、CPU 0.3853%、fill/submit P95 10.554/10.702 ms；混合 10 会话 RSS 最大
  15,286,272 B、CPU 0.2892%、P95 12.251/12.010 ms（0/1 会话与全部轮次 `losses=0`）；趋势与主测量
  一致，且最终代码仍以纯 Claude 10 会话 RSS 超 15,000,000 B 为由保留 Python 默认。
- 缩放 churn（10 基线会话，`--churn-s 60 --churn-interval-s 0.5`）：60s 内创建 113 个短命
  会话后稳定，`sessions_after_settle=10`（仅基线，无残留）；RSS 16,252,928 → 16,564,224 B
  （+0.31 MB），`fd_end=21`、`thread_end=19`，未发现持续增长。**完整 1 小时 churn 未执行**。

## 清理与复现入口

- 测试脚本均在 `mktemp` 隔离目录运行并在结束删除；未保留真实登录态、临时密钥或调试输出。
- 离线复现：`nvim --headless -u tests/minimal_init.lua -l tests/run.lua`；另见
  `tests/integration/hub_contract.py`、`tests/integration/plugin_js.py`、
  `bun tests/integration/agent_extensions.ts`、`(cd receiver && go test -race ./...)`。
- 真机 Pi/OMP 动作复现：`python3 tests/e2e/agent_extensions.py --pi-cli <pi> --omp-cli <omp>`；
  完整语音管线（合成 TTS + 真实 ASR + 确认窗）复现：`python3 tests/e2e/voice_agents.py --agents omp pi --pi-cli <pi> --omp-cli <omp>`。
- Codex U1 复现步骤与原始脱敏观测：`tests/e2e/codex.md`。
