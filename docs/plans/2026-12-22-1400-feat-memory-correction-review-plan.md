---
title: S2T 替换对照与记忆规则审核 - Plan
type: feat
date: 2026-12-22
artifact_contract: ce-unified-plan/v1
product_contract_source: ce-plan-bootstrap
execution: code
---

# S2T 替换对照与记忆规则审核 - Plan

## Goal Capsule

- Objective. 发送前能逐处回答“听成了什么、改成了什么、改错了怎么恢复”，还能把有用的手改教给下一次听写。
- Means. 确认窗下方默认展开对照，正文和列表双向定位。即时纠错与长期审核共用 s2t-memory 的预览和确认能力。
- Authority. 产品行为以 R 项为准，投递沿用现有目标和状态约束，规则写入以 CLI 实际校验为准。无法核对位置时停止该项编辑，无法核对版本时停止该项写入，普通发送仍可用。
- Execution. 一个 PR，先交付可视对照与恢复，再接入手改和审核。遵循 AGENTS.md 与 CLAUDE.md 的仓库约定。

---

## Product Contract

### Summary

每次打开确认窗，直接列出这一轮自动替换的全部词对。用户可以原样发送、只恢复一个词，或预览手改生成的规则。集中审核时再看跨录音证据和冲突。

### Problem Frame

同行有多个高亮词时，行尾的几个原词很难和正文一一对应。相同目标词还可能来自不同原词。用户要能看出是哪一次命中，并且知道一次恢复是否影响以后。现有插件只记录部分学习结果的数量，用户也很难发现值得保存的手改。

### Requirements

- R1. 本地与远程都按正文顺序默认展开全部有效命中，每次出现单列，展示实际原词 → 新词、序号和可验证来源。仅有建议时明确标“未应用”。没有内容时释放列表空间。
- R2. 打开时焦点留在正文。正文移到命中位置时标出对应行，列表选择时同步定位正文。折叠只影响本窗。保留正常发送、填入、切换目标、复制、润色和取消的含义。
- R3. 用户可保留、仅本次恢复、改为其他词或查看并停用规则。只恢复一个命中不改变长期规则，也不产生该处的保留票。停用须单独确认并说明当前正文是否变化。
- R4. 投递成功后才自动提交有效人工编辑和可归因的替换反馈。未改动的命中允许计为保留，不转成人工纠正。人工改回原文可能影响规则，界面须提示“仅本次恢复”的入口。
- R5. 手改后显示可解释的候选，可预览匹配范围、冲突及风险，明确保存后才能通过该入口写入长期规则。普通发送不等待分析。学习结果区分建议、已待审和已生效。
- R6. 管理面板按待审核、已生效、学习中、冲突、统计组织。支持查看证据、逐条批准或拒绝、停用、批量批准低风险待审项。保留现有命令入口。
- R7. 窄屏、无颜色、长词、多行、异步失败均可操作。正文、历史、复制和投递内容不含 UI 标记。新增日志不含词形与正文。

### Key Decisions

- 默认展开，允许临时折叠。Governs R1, R2. (session-settled: user-directed — chosen over collapsed summary: inspect all pairs immediately despite the extra space)
- 同时规划学习与审核。Governs R4, R5, R6. (session-settled: user-directed — chosen over confirmation-only scope: carry manual corrections through to review)

### 界面与操作

以下词对和计数均为合成示例。方括号数字表示显示层标记。首屏先读正文，再按相同序号核对。已替换用实线高亮，建议用下划线，选中行用箭头和反色。主题色失效仍可靠文字辨别。

```text
╭─ 确认文本                                      本地 ─╮
│ 用 [1]Neovim 打开 [2]Claude Code，再用 [3]Neovim 看 git hub。 │
│                                                      │
├─ 已替换 3 处 ─────────────────────────────── gz 收起 ┤
│  1   neo vim      → Neovim          个人规则         │
│› 2   cloud code   → Claude Code     个人规则         │
│  3   牛维姆       → Neovim          个人规则         │
├─ 建议 1 条 · 未应用 ─────────────────────────────────┤
│  S1  git hub      → GitHub          项目词库         │
╰─ Enter 确认   gm 核对   gs 建议   gr 手改   ? 帮助 ─╯
```

窄屏示例，列表已展开。固定远程目标、发送动作和当前位置，来源移入逐项详情。

```text
待发送 · Pi / dev
用 Neovim 打开 Claude Code
已替换 3 处              2/3
› 2 cloud code → Claude Code
gm 核对   Enter 提交   ^S 填入
```

| 所在位置 | 操作 | 可见结果 |
|---|---|---|
| 正文 | gm | 进入核对，优先选光标下的命中，否则选第一项 |
| 核对 | j / k | 滚动列表并定位对应词，显示完整原词、目标、规则和匹配方式 |
| 核对 | r | 仅本次恢复，行标为“已恢复”，原位可撤回该操作 |
| 核对 | e | 返回正文选中该词，按正常手改处理 |
| 核对 | d | 打开停用确认，显示影响范围，默认取消，停用不改当前文字 |
| 核对 | Enter / Esc | 回正文，分别保留定位或恢复进入前位置，均不发送 |
| 正文 | gz / gs / gr | 切换本窗列表、处理建议、打开手改预览 |
| 规则预览 | j / k，切换模式，明确保存 | 切换候选或模式后重新预览，等待期间禁用保存，Esc 逐层返回 |

在子界面隐藏正文发送提示，底栏只列当前可用操作。停用和长期保存都标明“立即生效，取消本次发送不会撤销”。键位仅在相关确认窗且功能可用时生效，帮助列出全部动作。

```text
手改 1/2     cloud code → Claude Code
匹配         [精确]   忽略大小写   规范化
会替换       cloud code
未覆盖       Cloud Code   cloud-code
风险         无已知冲突      示例文本
m 换模式     s 保存长期规则     Esc 返回

记忆管理     待审核  已生效  学习中  冲突  统计
待审核       2 项已选                 录音 / 天数
[x] neo vim     → Neovim                 6 / 3
[x] git hub     → GitHub                 4 / 2
[!] t max       → tmux 或 Tmax           查看冲突
空格 选择    Enter 证据    a 审核所选    q 退出
```

### Success Criteria

- 三处替换含两处相同目标时，首次打开即可辨认各自原词。光标已在目标时，普通模式用 gm、r 恢复该处，无须输入原词。
- 正常发送增加零次按键。列表超过一屏时有位置提示，最后一项可达，调整窗口后仍选中同一处。
- 体验验收让未看过实现的人完成“找出第二处原词、仅恢复它、保存另一处手改、下次核对”。记录误发、误写、求助和卡住步骤，误发或误写均阻止交付。

### Scope Boundaries

只覆盖 s2t-memory 提供的命中与建议。静态术语、ASR 内部修订和 AI 润色没有相同的归因信息，不伪造为个人规则。沿用当前记忆开关和策略，不启用 auto、不改变学习阈值、不持久化整句对照。无需改接收端或数据库。若需跨会话找回瞬时建议，再单独评估存储和隐私，当前只保留会话内词对。

---

## Planning Contract

### Key Technical Decisions

- KTD1. 在 `capture_memory_display` 取得实际展示快照后绑定共享的 NUI 详情区。用独立只读浮窗承载可滚动列表，正文用 extmark 关联序号。行尾提示无法容纳多条长词，单靠虚拟行又难以独立滚动。保留 `get_buf_text` 作为正文唯一出口。
- KTD2. 两个确认窗的 BufLeave 都可能在同标签内关闭父窗。正文、详情、受控子窗共同登记归属，延迟判断最终焦点，内部切换不关闭。跨标签保持父窗和附属窗一致，真正离开仍走既有关闭逻辑。发送中冻结编辑动作，子窗不继承发送键。关闭时销毁关联窗口、定时器和回调。
- KTD3. 使用 occurrence_id、rule_id、revision 与原始区间区分命中。学习快照保留原坐标，编辑中的位置跟随 extmark。操作前复核当前切片与阶段，覆盖、删除或无法定位时显示“已编辑”，禁止旧操作。详情按需读取规则，版本不符时只显示已知信息，禁止根据新版本推测旧来源。
- KTD4. 对仅本次恢复，在学习副本中反向消除该次编辑并移除对应 applied 引用，保持其余引用的展示坐标。撤回恢复则撤销这两项排除。与格式化、采纳建议统一追踪位置，无法无损还原时丢弃受影响阶段的学习并提示，不更改发送文本。直接删引用但留下反向差异会误学，单纯还原又会误计 kept。
- KTD5. `s2t-memory` 的 `analyze` 接受 before、after、applied。只在 ASR 阶段对剔除工具改动后的快照异步分析，停输约 300 ms 合并请求。会话、阶段、编辑版本或请求序号不符即丢弃。发送后用 learn 实际结果更新会话候选，以词对去重。候选没有位置时只列词对，禁止猜测高亮。
- KTD6. 复用 CLI 结构化请求和校验。预览与写入绑定库代次、关联规则版本、词对、模式和所需 token。新规则默认精确，已有规则继承模式。旧预览、冲突或重复均刷新后交用户决定。显式保存的手改不再重复作为人工证据提交，以实际写入成功为准。写入中发送时立即投递，仅延后学习至结果返回，结果不明时跳过相关阶段并提示复查。

### High-Level Technical Design

| 用户行为 | 正文或持久化效果 | 给学习端的内容 |
|---|---|---|
| 未改直接发送 | 保留目标 | 有有效 ASR 引用才提交相同快照 |
| r 恢复一处 | 本次使用原词 | 按 KTD4 排除此处 |
| 手动打回原词 | 可触发原规则暂停 | 保留真实差异与引用 |
| 手动改为第三词 | 使用新词 | 交由 CLI 判断竞争或未知，不自动建别名 |
| 接受建议或排版 | 仅按所选操作生效 | 排除工具差异，保留独立手改 |
| 润色 | 建立新阶段 | 只记录各阶段人的编辑，不把模型改写作为证据 |
| 取消、失败或结果未知 | 不追加学习 | 已明确提交的管理操作仍独立生效 |

### System-Wide Impact

本地成功沿用实际插入结果，远程仅 filled 或 submitted 结束学习会话，accepted 和单独的 ok 均不算。保留现有事件幂等和目标授权。NUI 不可用时沿用原确认路径，不把正文交给新面板托管。管理命令按结构化参数传词，不拼接命令字符串。

当前 CLI 的 reject 和 disable 只接受 ID，无法原子校验版本。确认前后重新读取核对，发现变化或结果不明时停止并提示复核，不自动重试。并发外部写入仍有时间窗口，界面需明确操作对象是整个规则 ID。批量入口仅使用支持版本校验的批准接口。

---

## Implementation Units

### U1. 共享替换对照与定位

**Goal:** 同一份数据驱动两类确认窗，首屏可直接核对。 **Requirements:** R1, R2, R7. **Dependencies:** 无。

**Files:** `lua/s2t/core/orchestrator.lua`、`lua/s2t/ui/nui/confirm.lua`、新增 `lua/s2t/ui/nui/memory_details.lua`、`tests/integration/confirm.lua`、`tests/integration/memory.lua`。

**Approach:** 按 KTD1–3 替换原行尾注释。将本地建议处理和两个窗口的公共数据绑定分离，为远程传入建议与处理回调。列表与正文共用尺寸预算，优先保留正文至少一半可用行，列表至少一行，按显示列宽切分。超长词选中后可换行查看全文。极小屏用可切换的全宽详情页并保留计数。调整尺寸重算布局。高亮关闭时仍有文字对照，建议开关独立生效。

**Patterns:** 沿用 `Session:set_before`、`map_suggestions_to_display` 和远程边框提示。先固定现有焦点和目标行为。

**Test scenarios:** NUI 集成覆盖真实窗口与键位，终端颜色另做目视验收。

1. 三次命中两个同名目标，分别定位正确，复制和发送逐字节等于正文。
2. off 不启动 CLI，observe 无自动替换，空结果无空白面板。
3. 核对和建议菜单进出不触发父窗取消，切换标签再返回保持选项，离开后无残窗。
4. 远程 Tab 改目标后查看详情，Enter 仅在正文提交，Ctrl-s 仍填入。发送中不能通过子窗改稿。
5. 在核对列表按 Ctrl-s 不填入，按 Enter 仅返回正文，模拟接收端调用数保持为零。

**Verification:** 两类窗口均可从第一项走到最后一项并回正文，不丢光标和发送目标。

### U2. 单次恢复与反馈归因

**Goal:** 临时例外不影响后续规则，正确替换能收到反馈。 **Requirements:** R2–R4, R7. **Dependencies:** U1。

**Files:** `lua/s2t/memory/session.lua`、`lua/s2t/core/orchestrator.lua`、`lua/s2t/ui/nui/memory_details.lua`、`lua/s2t/ui/nui/confirm.lua`、`tests/unit/memory_experience.lua`、`tests/integration/memory.lua`。

**Approach:** 按 KTD3–4 实现恢复、撤回、编辑和规则详情。处理原生 undo/redo 后重新核验标记。统一两个 finalize 路径的提交条件。回退提示不抢焦点。停用复用管理请求及独立确认，返回后刷新关联行。

**Patterns:** 复用 excluded_edits、阶段快照与 submitted 防重。先为现有不变快照和远程回调加特征测试。

**Test scenarios:** 单测断言实际载荷，真实 CLI 隔离库核对最终反馈。

1. 有命中无编辑时成功提交一次 kept，无命中无编辑仍零提交。
2. 恢复第二个同名词，只第一处计 kept，恢复项无正负反馈且原规则仍 active。
3. 前插中文、格式化、恢复、撤销后再编辑，独立手改保留，重叠无法还原时无错误学习。
4. 直接手改回原词和改为第三词分别保留真实证据，过期规则不影响新版本。
5. 取消、失败、未知无学习，重复终态只提交一次，润色阶段不重复呈现旧命中。

**Verification:** 对照最终正文、学习载荷和 CLI 反馈三者，确认每处只得到预期结果。

### U3. 手改候选与规则预览

**Goal:** 直接从本次编辑形成可核对的规则。 **Requirements:** R4, R5, R7. **Dependencies:** U2。

**Files:** `lua/s2t/memory/client.lua`、`lua/s2t/memory/session.lua`、`lua/s2t/core/orchestrator.lua`、新增 `lua/s2t/ui/nui/memory_preview.lua`、`lua/s2t/ui/nui/confirm.lua`、`tests/unit/memory_client.lua`、`tests/integration/memory.lua`。

**Approach:** 按 KTD5–6 增加只读 analyze 适配，复用 rule_suggestions 校验。gr 打开预览，m 切换模式，s 明确保存。已有待审项走 confirm approve，新词走 confirm add。无法可靠识别词对时说明原因，不从句子改写猜规则。发送后仅提示候选数及面板入口，瞬时建议保存在当前 Neovim 会话，按项目隔离。

**Patterns:** 沿用 client.request 的超时、参数校验及 confirm 的代次约束。

**Test scenarios:** 客户端测试协议与错误，集成测试异步顺序及用户可见状态。

1. 连续编辑两次，第一响应晚到或窗口已关均不刷新旧候选。
2. 大小写、短词和连接符切换模式后刷新覆盖示例，旧 token 不可保存。
3. 取消预览零写入，保存失败保留正文，重复按保存只写一次。
4. CLI 缺失、超时或无建议仍能发送。保存成功后取消发送，规则仍可查询。
5. 保存规则后立即发送，投递不等待写入。成功后仅排除唯一可定位的已保存手改，无法唯一定位时按 KTD4 跳过该阶段并提示。明确写入失败时仍按原手改学习。

**Verification:** 隔离库保存后下一次 active 转写命中，取消路径不新增规则。

### U4. 记忆审核与冲突处理

**Goal:** 从候选进入证据详情并安全完成审核。 **Requirements:** R5–R7. **Dependencies:** U3。

**Files:** `lua/s2t/commands.lua`、`lua/s2t/memory/client.lua`、新增 `lua/s2t/ui/nui/memory_review.lua`、`tests/integration/memory.lua`、`tests/unit/memory_client.lua`。

**Approach:** 无参 `:S2TMemory` 打开面板，help 保留旧帮助。1–5 切页，空格选择，a 展示批准清单，Enter 看详情，拒绝与停用单项确认。按页加载 list、observations、stats，详情用 explain。进入分组审核前说明词形展示与 CLI 可能执行的维护。区分临时建议、ready 观察和 pending 规则，前两者走 U3 预览。未知数据用“暂无数据”。冲突、暂停和竞争目标仅允许单独处理，涉及替代时列出将停用的规则并再次确认。

**Patterns:** 沿用 commands 的参数补全、管理结果处理和 approve-batch 原子语义。

**Test scenarios:** 集成覆盖选择和刷新，CLI 验证批次实际状态。

1. 空库、未初始化、查询失败分别展示状态，不自动建库。
2. 同一来源两个目标时不能混入批量，取消冲突确认保持原规则。
3. 批次一项版本变化则整批未批准，刷新后选中项按 ID 核对。
4. 旧页响应晚到不覆盖当前页，包含空格和引号的词可准确查询。
5. 无参打开面板，help 和 --help 仍显示帮助，已有子命令不创建面板。

**Verification:** 批准后重新查询与界面一致，旧命令和帮助仍可用。

### U5. 终端体验验收与文档

**Goal:** 让新用户靠界面发现常用动作。 **Requirements:** R1–R7. **Dependencies:** U4。

**Files:** `tests/integration/confirm.lua`、`tests/integration/memory.lua`、`docs/s2t-memory.zh.md`、`doc/s2t.txt`、`README.md`。

**Approach:** 将下方矩阵固化为可复现样例。同步帮助、开关说明和临时恢复与手动回退的区别，修正现有“仅记录计数”的过时描述。

**Test scenarios:** 自动检查布局边界和按键，人工复核可读性与操作成本。

1. 120×36、80×24、48×12 逐级缩放，列表含 20 条及超长中英混排，末项可读。
2. 浅色、深色、单色下均分清替换与建议。检查全角标点、组合字符和 emoji 无截断乱码。
3. 仅靠底栏与帮助完成成功标准中的任务，记录卡点并复验。

**Verification:** 保留合成数据的常规、窄屏、冲突和失败状态截图及按键记录供评审。

---

## Verification Contract

- 按 CLAUDE.md 执行仓库完整离线测试，确认 tests/run.lua 中 NUI 和 memory 集成实际运行。使用模拟接收端，禁止向真实会话发送样例。
- 真实 CLI 用临时数据目录与合成词对，验证反馈、模式预览、版本冲突、批准后复现。缺少依赖或跳过时明确记录，不把模拟结果当作真实验证。
- 逐项核对 U5 矩阵。对比编辑、复制、历史和投递结果，检查日志只新增状态与计数。快速开关窗口后没有遗留回调改变下一轮。

---

## Definition of Done

U1–U5 各自验证通过。默认展开在两种确认窗均成立，单次恢复无误学，直接发送无额外步骤，显式保存可复现，冲突无法静默覆盖。提交验收记录、界面截图与帮助更新，列出仍受 CLI 限制的并发行为。
