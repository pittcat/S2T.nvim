# S2T.nvim cmux 语音输入验收报告（运行 `20261217-011917`）

- 运行编号：`20261217-011917`（2026-12-17，上海时间）
- 基线提交：`c3aca48`（工作区含本轮未提交实现；未替换用户既有工作区）
- 环境：macOS Darwin 24.6.0，Neovim 0.13.0，cmux 0.62.2 (77) `[6c203b514]`，Claude Code 2.1.348，Codex CLI 0.177.4（独立 `CODEX_HOME`），DeepSeek `deepseek-v4-pro`，Doubao ASR
- 范围：Pi 不在本轮范围，未标为兼容；真实测试只使用隔离的测试会话、workspace、插件目录、hub state 与临时 `CODEX_HOME`，未向用户既有 Agent 会话发送输入。

## 结论摘要

| 项目 | 结果 |
|---|---|
| Claude Code 2.1.348 安全接收端 | **已验证可用**：官方 plugin function hooks + 本机 loopback receiver hub；生产适配器已启用 |
| Codex CLI 0.177.4 安全接收端 | **阻塞**：无既有会话内 composer 草稿读取/填入/提交接口；`codex queue` 违反草稿/原子校验 |
| 离线自动化套件 | **全部通过**：含本地 loopback HTTP 适配器协议测试与插件 setup 校验（`evidence/offline-tests-full.log`） |
| Claude Code 真机 V1–V10 | **V1–V10 全部通过**（V1 使用合成 TTS 经虚拟音频回环，人工口述未执行；详见限制） |
| Codex CLI 真机 V1–V10 | **V1–V10 全部阻塞**（不由离线/模拟结果折算通过率） |
| Definition of Done 总体 | **仍为阻塞**：Codex 端缺少安全接收端；人工语音/人工视觉复核未完成，因此不宣称整体完成 |

## 本轮实现

- 新增 Claude 会话内接收端：
  - `lua/s2t/output/claude_plugin/`：插件清单、`hooks/hooks.json`（`modules: ["./receiver.js"]`）与 `hooks/receiver.js`。在既有 TUI 会话内轮询本地 hub；用 `$.prompt.read/fill/submit` 在同一个处理函数内核对忙碌/草稿并执行仅填入或提交；提交保留 `asUser: true` 与插件 origin；HTTP 带 2s 超时与 hub 重启自动重新登记。
  - `lua/s2t/output/claude_receiver_hub.py`：`setup` 生成 `0600` 状态文件与 `0700/0600` 渲染插件；`serve` 只监听 `127.0.0.1`，通过 `lsof` PID + `~/.claude/sessions/<pid>.json` + `ps eww` 的 `CMUX_SURFACE_ID` 绑定当前用户会话，发放随机会话 token；校验匹配回执；拒绝未投递/已投递超时分别返回明确失败/未知；正文投递后立即从 pending 清除，不写日志/不进入进程参数；`--test-faults` 仅用于验收注入丢回执。
  - `lua/s2t/output/claude.lua`：启用 `supported=true`/`fill_supported=true`/`submit_supported=true`；纯 Lua `uv` loopback HTTP 客户端（控制 token 在头部、正文在请求体），按连接/写入阶段区分明确失败与未知；未配置状态文件时安全返回 `receiver_not_configured`。
  - `lua/s2t/config/schema.lua`：校验 `output.cmux.claude_receiver`（`state_file`/`url`/`token`/`timeout_ms`）。
- 既有 U2–U4 实现保留并回归：目标绑定/隐藏与闪烁失败提示、确认浮窗远程/本地按键、调度串行/锁/未知回执、编排器 unified confirm、历史与本地策略。
- 修复本地选区润色：`lua/s2t/util/buffer.lua` 在活动可视模式使用 `v`/`.` 实时选区；`S2TPolish` 注册 `range=true` 以支持从可视选择执行（`lua/s2t/commands.lua`、`lua/s2t/core/orchestrator.lua` 传入显式 range），避免早先 `:S2TPolish` 从可视选择报 `E481` 或依赖陈旧标记。
- 自动化测试：新增 `tests/integration/claude_adapter.lua`（插件渲染/权限/占位符、原始 HTTP 请求字段与 token、成功/授权失败/丢回执未知/连接拒绝分类），并更新 `tests/unit/dispatch.lua`、`tests/e2e/cmux.lua`（真实可视选区模拟）。
- 文档：更新 `docs/cmux-compatibility.md`、`README.md`、`README.zh.md`、`doc/s2t.txt`、`docs/README.md`、`docs/README.zh.md`、`tests/e2e/voice.md`。

## 自动化测试

```text
$ nvim --headless -u tests/minimal_init.lua -l tests/run.lua
PASS simulated fill + 6 state changes
PASS simulated submit + 6 state changes
SKIP cmux (set S2T_CMUX_PROBE=1 for read-only checks)
PASS target unit suite
PASS dispatch unit suite
PASS receiver integration suite
PASS claude adapter integration suite
PASS confirm integration suite
PASS e2e cmux offline suite
exit=0
```

日志：`evidence/offline-tests-full.log`；干净环境 `env -i` 运行日志：`evidence/offline-tests-clean-env.log`。前次运行已另外验证：故意插入断言失败时子进程返回非零（见 `docs/acceptance/20261216-225749/evidence/`）。

## Claude Code 2.1.348 真机 V1–V10 记录

目标/对照匿名标识：目标 A=`e71577b1-944e-4d67-af02-33d989d22d4e`（session `…`，下称 A），目标 B=`b88f0f11-8131-4a58-9d71-cb0ad69dfe7e`（下称 B），隐藏/临时目标在对应用例注明；对照 Codex 使用独立 `CODEX_HOME` 真实 TUI，基线用户消息 0。复核人：自动化代理采集；V1/V2 需人工复核项见“限制”。

| 用例 | 目标/方法 | 预期 | 实际 | 证据 | 结论 |
|---|---|---|---|---|---|
| V1 | 真实 `:S2TRecord`/SoX + 合成 TTS（Meijia）经虚拟音频 Oray 回环 → 真实 Doubao ASR → 确认浮窗 Enter → hub/plugin → 目标 B（测试代号 `白鹿-84`，数字 `5286`） | 原会话一条匹配用户消息，随后助手回复含代号与数字；预览不投递 | ASR=`请只回复本会话的测试代号后接数字5286，不调用工具。`；等待预览期间 A/Codex 不变；Enter 后 B 新增 1 条精确用户消息，助手回复 `白鹿-845286`；A/Codex 计数不变；源 buffer 不变 | `evidence/V1/result.json`、`v1-recording-mid-small.png`、`v1-confirm-small.png`、`v1-final-small.png`、`nvim_confirm_screen.txt`、`target_screen_after.txt` | **通过**（音频为合成 TTS 回环，非人工口述；原始音频留在本地） |
| V2 | A、B 同 workspace 可见；快捷键打开确认、真实 `Tab` 切到 B、`f` 重闪、`q` 取消 | 对应区域闪烁且可恢复，非目标无闪烁，零投递，焦点/工作区不变 | 预览事件：A `visible=true, flashed=true`；Tab 后 B `visible=true, flashed=true` 且边框短标识 `5551133e` 改变；`f` 再触发 B flashed；f 帧序列 `f-frame-3.png` 与其它帧有像素差异；取消后浮窗关闭、A/B/Codex 计数不变、工作区保持选中 | `evidence/V2/result.json`、`v2-confirm-A-small.png`、`v2-confirm-B-small.png`、`f-frame-3-small.png`、`screen-confirm-A.txt`、`screen-confirm-B.txt` | **通过**（逐帧截图与事件日志；未录视频，人工视觉复核待补） |
| V3 | 打开确认绑定隐藏 workspace 同名 Claude 会话；再对可见目标用只拦截 `trigger-flash` 的真实 cmux wrapper 模拟闪烁失败 | 明示隐藏/闪烁失败原因；不自动跳转、不误报成功、零投递 | 隐藏边框含 `[隐藏：工作区未选中]`，选中 workspace 保持主 workspace；模拟失败边框 `[闪烁失败：flash_failed]`，`status=ok, visible=true` 与失败原因并存；两者零投递 | `evidence/V3/result.json`、`v3-hidden-target-small.png`、`v3-flash-failure-small.png`、`screen-hidden.txt`、`screen-flash-failure.txt` | **通过** |
| V4 | 两 tab 分别绑定 A/B；转写中切页返回；临时 Tab 改选；真实 DeepSeek `vibe coding` 润色；接受后返回确认再提交；正反各一次 | 仅最终目标收到逐字等于润色结果的文字；默认绑定不变；下次预览仍用原绑定 | forward：A 默认→Tab 选 B，DeepSeek 将 `呃，那个，请…后接数字4739，不调用工具。` 润色为 `请只回复本会话的测试代号，后接数字4739，不调用工具。`，仅 B 收到该文本并回复 `白鹿-844739`；reverse：B 默认→临时选 A，仅 A 收到润色文本并回复 `青松-86 4739`；两次另一目标零变化；`target.get` 仍为 A/B，下一次预览分别默认 A/B | `evidence/V4/result.json`、`v4-forward-*.png`、`v4-reverse-*.png`、`screen-forward-compare.txt`、`screen-reverse-compare.txt` | **通过** |
| V5 | 确认正文替换为 806 字节/10 行中文、空行、```lua 代码块、字面 `\\n` 反斜杠与 24 段长文；按真实 `Ctrl-S` 仅填入；再开确认按 Enter 尝试覆盖 | 逐字填入且无新回合；再次发送被拒绝且草稿不被覆盖 | 填入成功（插件在会话内比对 `after.text === text`），目标屏幕快照含代码块/反斜杠/长文结尾；B 用户/助手增量均 0，A/Codex 不变；第二次发送返回 `draft_present`，`state=failed`、正文保留、目标前后屏幕文本完全一致、零回合增量 | `evidence/V5/result.json`、`v5-confirm-before-ctrl-s-small.png`、`v5-target-draft-small.png`、`v5-draft-rejected-small.png`、`target_screen_after_fill.txt`、`target_screen_after_reject.txt`、`corpus.txt` | **通过** |
| V6 | 目标 A 空草稿上确认多行中文/代码块正文，真实快速按键 `<CR><CR>`；并验证成功重闪 | 仅 1 条完整用户消息、无拆分；成功后只目标重闪 | 用户消息增量 1、正文逐字等于多行确认文本；助手回复含 `青松-86 8642` 与多行代码块/`END-V6`；提交后 preview 日志仅新增 1 条 A `visible=true, flashed=true`，B/Codex 不变 | `evidence/V6/result.json`、`v6-multiline-confirm-small.png`、`v6-after-submit-small.png`、`screen-confirm.txt`、`target_A_screen_after.txt`、`text.txt` | **通过** |
| V7 | 确认浮窗预览后分别：关闭目标 workspace；退出到 Shell；在同一 surface/cwd 以同名 `S2T-V7-20261217-011917` 重启新 session；再提交预览旧快照 | 预览后目标失效：只显示目标失效、原文保留可复制；Shell/新会话输入为空 | 关闭目标后 Enter 失败并保留原文，`y` 复制成功（`+` 寄存器等于正文）；`/exit` 后 shell 屏幕捕获无输入内容；同名新会话上线（新 sid）后对旧快照 Enter 仍失败；新会话 transcript 用户消息 0、屏幕输入框为空且无旧文本；A/B/Codex 不变 | `evidence/V7/result.json`、`v7-closed-target-small.png`、`v7-stale-snapshot-small.png`、`v7-relaunch-target-small.png`、`shell_screen_after_exit.txt`、`relaunch_target_screen.txt` | **通过** |
| V8 | 分别在已有草稿（B）、忙碌长回合（新目标 D）、manual 权限授权弹窗（新目标 E）时用确认浮窗尝试 `Ctrl-S` 与 `Enter` 两种动作 | 两种动作均明确拒绝；原草稿/回合/授权弹窗不受影响，正文保留 | 已有草稿：两次均 `draft_present`，目标屏幕前后完全一致、transcript 不变；忙碌：两次均 `busy`，长回合仅新增 1 用户/1 助手消息，草稿无尝试文本；授权：两次均 `busy`，Write 授权弹窗仍在、目标文件始终未创建、transcript 不变，Esc 取消后弹窗关闭且文件未创建 | `evidence/V8/result_v8draft.json`、`result_v8busy.json`、`result_v8approval.json`、`v8-*-small.png`、`approval_target_before.txt`、`approval_target_after.txt` | **通过** |
| V9 | 投递前杀掉本地 hub 后按 Enter；重启 hub 等待自动重新登记；启用 `--test-faults` 丢弃下一次插件回执后提交 | 前者零写入且明确失败；后者写入一次但结果为未知且不重试，编辑后才解除未知 | hub 断开：返回 `failed, definite=true, code=hub_unavailable`，目标用户消息不变、正文保留；重启后 hub 自动重新登记 session；丢回执：7.40s 后返回 `status=unknown, definite=false, code=receipt_lost`，目标恰好收到 1 条精确消息；未知期间再次 Enter 未派发（log 不增）、无重复写入、状态保持 unknown；编辑正文后回到 pending，未再自动投递 | `evidence/V9/result.json`、`v9-pre-disconnect-failed-small.png`、`v9-lost-receipt-unknown-small.png`、`screen-unknown.txt` | **通过** |
| V10 | `target.clear` 清除当前 tab 绑定；真实本地转写后复制/取消/Enter 粘贴/Ctrl-S 粘贴两次；真实可视选择 `v$` + `:S2TPolish` 调真实 DeepSeek | 本地行为与预期一致，无远端调用，目标不变 | 复制 `+` 等于 ASR 文本；取消后 buffer 未变；两次粘贴均插入完整文本；可视选区润色对比窗显示原文与润色结果，接受后仅替换所选第二行、第一行保持不变；dispatch 日志 0 条，A/B/V9/Codex transcript 均不变 | `evidence/V10/result.json`、`v10-local-pastes-small.png`、`v10-local-polish-compare-small.png` | **通过** |

角色与轮次增量脱敏节选见 `evidence/transcript_excerpts.md`；原始 transcript 与音频未纳入仓库，测试结束后已随临时目录清理。

## Codex CLI 0.177.4 记录（V1–V10）

原因：未找到满足 KTD2 的既有会话接收接口，详见 `docs/cmux-compatibility.md` 与 `evidence/Codex/README.md`。以下全部为阻塞，未用离线/模拟测试替代真机投递。

| 用例 | 方法/阻塞 | 结论 | 证据 |
|---|---|---|---|
| V1 | 无法安全投递真实语音文本到既有 Codex TUI；`codex queue` 在草稿存在时启动新轮次且无动作完成回执 | **阻塞** | `docs/cmux-compatibility.md`、`docs/acceptance/20261216-225749/evidence/codex-live-probe-timeline.txt` |
| V2 | 目标选择/闪烁/取消的 UI 与 cmux 定位已完成离线及 UI 真机验证，但“确认提交到 Codex 目标”的路径阻塞；无可安全填/提交的接收端 | **阻塞**（仅 UI/定位已验证，不折算通过） | `docs/acceptance/20261216-225749/report.md`、`docs/cmux-compatibility.md` |
| V3 | 隐藏目标/闪烁失败提示已验证（定位层），但 Codex 端安全接收层不存在 | **阻塞** | 同上 |
| V4–V9 | 均依赖 Codex 既有会话接收端（仅填入/提交/拒绝/回执/退出失效），当前无安全接口 | **阻塞** | `evidence/Codex/README.md`、`docs/cmux-compatibility.md` |
| V10 | 本地行为与客户端无关，已由离线套件及 Claude 轮次验证；Codex 回避/回放策略保持本地；不据此宣称 Codex 端通过 | **阻塞**（客户端端到端流程未完成） | `evidence/offline-tests-full.log`、`evidence/V10/result.json` |

## 限制与遗留风险（如实列出）

1. **Codex 端仍阻塞**：`codex plugin` 仅市场管理；生命周期 hooks 无 composer 读写/填充/提交；`tui_extensions_statusline` 实验且只读 MCP statusline 无法写 composer；app-server v2 schema 无草稿/填充字段；`codex queue` 会绕过草稿保护。需要上游提供既有 TUI 会话内的结构化 composer 接收接口（读取草稿/空闲/授权状态 + 原子 fill/submit + 匹配回执 + 退出失效）。
2. **V1 音频来源**：设备麦克风链路无法由自动化代理产生人工口述语音；本轮跑通真实 `:S2TRecord`/SoX、真实 Doubao ASR、真实确认浮窗、真实 hub/plugin 与真实 Agent 回复，但音频语料为合成 TTS，经 Oray 虚拟音频设备回环送入录音链路。人工口述与真实麦克风人声未执行。原始音频未提交仓库，测试结束后已随临时目录清理。
3. **视觉证据**：V2 使用逐帧截图（其中 `f-frame-3.png` 含闪烁变化）与真实 preview 事件日志，没有连续录屏；V1/V2 的人工视觉/听觉复核未执行，按计划需人工复核。
4. **Claude 版本依赖**：依赖 Claude Code 2.1.348 的官方 plugin function hooks（`$.prompt.read/fill/submit`）；旧版本或未加载 `--plugin-dir` 插件的会话会以明确失败（`target_unavailable`/`receiver_not_configured`）拒绝，不会回退到裸终端写入。hub 需保持运行；hub 重启后插件会自动重新登记（V9 已验证），但会将被替换会话的在途请求标为未知。
5. **本地行为变更说明**：修复了真实可视选择下 `get_visual_range` 依赖陈旧标记及 `:S2TPolish` 不接受 range 的问题；无选区时仍保持最近转写/当前行本地流程，自动化回归通过。
6. **Pi**：不在本轮范围，未验证，未标为兼容。

## 清理结果（已执行）

保留下来的仅是本报告与脱敏证据；测试期间创建的 cmux 测试 workspace（主测试 workspace、V7/V8/V9 目标 workspace、Codex 对照 workspace）、渲染插件、hub 进程、隔离 session 注册表/transcript、临时 `CODEX_HOME`/音频/测试文件、临时 `/tmp/s2t-*` 探针均已停止并清理；音频默认设备已恢复原值（输出 SRS-XB100 / 输入 SRS-XB100），cmux 选中 workspace 已恢复为用户原 `workspace:3`（S2T.nvim）。如需复核，按 `docs/cmux-compatibility.md` 的复现步骤重新创建临时测试目标。
