# S2T.nvim 个人术语记忆（s2t-memory）

本页说明启用、数据位置、查看效果和排查。完整协议与存储细节见 `s2t-memory` 仓库的 `README.md`、`docs/operations.md`、`docs/protocol-v1.md`。

## 默认状态

- 默认 `memory.mode = "off"`：不启动 `s2t-memory` 子进程，不改变原有转写/润色/确认/投递流程。
- 默认不会创建本地数据库；只有显式启用 `observe`/`active` 后重启 Neovim，或手动执行 `:S2TMemory init`（等价 `s2t-memory memory init`）才创建目录与库。
- 测试使用隔离临时目录，不触碰默认数据目录。

## 安装与配置

CLI 二进制需在 PATH 中，或把 `memory.bin` 配成绝对路径：

```bash
cargo build --release --locked -p memory-cli --bin s2t-memory --features unicode,pinyin,spelling   # 在 s2t-memory 仓库执行
install -m 0755 target/release/s2t-memory ~/.local/bin/s2t-memory
s2t-memory --version   # 0.1.0 (protocol 1, schema 6)
s2t-memory setup       # 查看已编译的 enhance_options
```

在 S2T 配置文件（默认 `stdpath("data")/s2t/config.json`；本机 macOS Neovim 实测为 `~/.local/share/nvim/s2t/config.json`）加入：

```json
{
  "memory": {
    "mode": "off",
    "cli_mode": "suggest",
    "bin": "s2t-memory",
    "data_dir": "~/Library/Application Support/s2t-memory",
    "enhance": "unicode,pinyin,spelling",
    "resources_dir": "",
    "timeout_ms": 100,
    "learn_timeout_ms": 2000,
    "manage_timeout_ms": 5000,
    "highlight": true,
    "suggestions": true,
    "smart_format": true,
    "context": { "project": true, "document": true, "session": true }
  }
}
```

`mode`：插件自身的展示/学习模式，`off`（默认，不启动记忆进程）| `observe`（只收集待审项，永不改展示文本）| `active`（后台自动应用已批准规则，可选高亮）。使用体验与未接入记忆前一致，不需要额外确认窗口操作。

`cli_mode`：CLI 请求的 `mode` 字段，`off` | `suggest`（默认）| `protect`，随 `correct`/`learn` stdin 发送。`off` 跳过轻量词表、走精确/核心路径；`suggest` 返回只读建议（`correct.suggestions`、`learn.enhanced_candidates`），不修改正文或 `applied`；`protect` 仅对当前 revision 明确自动生效的 active 规则拦截高风险短词命中，人工规则保持原输出并在 `warnings` 报告风险。插件只在后台校验/记录这些字段的计数，不会弹出额外任务窗口、不会自动确认建议。

`enhance`：可选逗号列表，插件在 `correct` 命令中追加 `--enhance <LIST>`；默认空字符串不传该参数（基线建议）。正式构建支持 `unicode,pinyin,spelling`（NFC/受控全半角规范化、拼音同音/声调/受限近音、ASCII 拼写相似），`index` 为未发布实验项。列表只允许这些选项且会校验格式；使用前用 `s2t-memory setup` 确认 `enhance_options` 包含对应选项，未编译选项会返回 `bad_arguments` 并由插件按故障降级回退原文。增强建议只读，不修改正文、`applied` 或数据库。

`resources_dir`：可选外部词表目录，非空时作为全局 `--resources-dir <DIR>` 传给所有 CLI 调用；空字符串使用二进制内嵌词表（`S2T_MEMORY_RESOURCES_DIR` 环境变量仍由 CLI 继承）。缺失/无效目录时 CLI 回退精确路径并返回 `enhancement:"unavailable"`，不影响转写体验。

- `correct` 响应中的 `mode`、`enhancement`、`suggestions`、`warnings`、`interceptions` 以及 `learn` 响应中的 `mode`、`enhancement`、`enhanced_candidates` 都会由客户端校验（范围、原文切片、字段类型）；旧版 CLI 缺少这些字段时保持兼容。插件日志只写计数，不记录正文/词形；发送后的瞬时建议仅按项目保存在当前 Neovim 会话（不持久化），也不会自动写入规则。
- 若词表/增强配置失效使 CLI 返回 `bad_arguments`，`correct` 按既有故障降级回退原文，不阻塞转写；修复配置或换回不带 `--enhance` 的配置即可恢复。

注意：用户批准的纠错文字可能随既有润色或投递流程发送；首次启用时需知悉。`active` 下会跳过内置 `terms.correct`，避免内置规则二次覆盖已批准术语。

## 规则匹配模式（schema 6）

规则新增 `match_mode`（`exact` 默认 / `case_insensitive` / `normalized`）。旧库升级到 schema 6 后全部保持 `exact`，不改变 revision、状态、证据、时间或激活关系；首次升级前生成 `memory.sqlite3.bak.v5`（`0600`），已有 `bak.v4` 等旧备份保留不覆盖。必须使用 schema 6 兼容的 `s2t-memory`；旧二进制不得写入 schema 6 库。

- `normalized` 仅接受 ASCII 英数词段及约定连接符（0–4 个横向空白或一个短横线两侧各 0–1 空白；来源中分隔符至少一个字符），支持宽容 ASCII 大小写、白名单全角英数/空格/连字符与词间连接；拒绝首尾分隔符、空词段、双连字符、下划线和斜杠等来源。单字素仍不自动替换。
- 两字符及以下纯英文来源（如 `go`、`us`）默认只推荐 `exact` 并提示风险；手动选择放宽模式前先运行 `:S2TMemory preview ...` 取得绑定代次/规则内容/模式的 `preview_token`，再传 `--preview-token` / JSON `preview_token` 写入，缺失返回 `preview_required`，过期返回 `stale_suggestion`。预览、编辑或审批既有规则时带上 `--rule-id ID`，令牌才会绑定该规则版本；新建规则省略该参数。
- 同区间冲突按 `exact` > `case_insensitive` > `normalized`；同层不同目标保留原文并报告 `ambiguous`；不同区间先精确层，再大小写层，最后规范化层，层内起点靠前/同起点较长优先；被精确规则压制的宽松候选在预览诊断中标记 `shadowed_by_exact` 与获胜规则 ID。保护区、标识符与全角邻接边界始终优先。
- 插件只读管理命令：
  - `:S2TMemory preview --source S --target T [--match-mode M] [--text TEXT] [--rule-id ID]`：展示当前/拟变更规则集的真实或模拟（未传 `--text` 时标为模拟）命中、字节范围、跳过原因（`matched`/`protected`/`boundary`/`already_canonical`/`ambiguous`/`overlap`/`shadowed_by_exact`/`invalid_source`）、冲突、推荐/覆盖示例和预览令牌；不写库。
  - `:S2TMemory mode-preview --ids ID,... [--to-mode M] [--samples FILE.jsonl] [--details] [--output FILE]`：生成只读批量模式变更清单（`db_generation`、规则 ID、预期版本、原/新模式、冲突、令牌、跳过原因；可选 JSONL 样本回放汇总，需显式 `--details` 才含明细）。
  - `:S2TMemory mode-apply --manifest FILE`：仅处理清单 `selected=true` 条目，在单事务中校验代次、版本、旧模式、最新冲突与令牌；失败整笔回滚零写入，并返回 `reverse_manifest` 用于回滚。
- 写入命令支持模式与令牌：`add --match-mode M`、`edit ID --match-mode M [--expected-revision N]`、`approve ID [--expected-revision N] --match-mode M [--preview-token T]`、`approve-batch ID@revision[@match_mode[@preview_token]] ... [--match-mode M] [--preview-token T]`、`confirm add|approve ... [--match-mode M] [--preview-token T]`。未传模式时新建默认 `exact`，编辑/审批继承当前模式；同值仅改模式重复提交不增加版本。
- `:S2TMemory list` / `review --group-by-term` 展示当前模式、推荐模式/理由/风险、覆盖/不覆盖示例与冲突规则 ID/目标/状态。`learn` 返回的只读 `rule_suggestions` 与 `correct` 可选 `diagnostics` 由客户端校验；日志只记录 `rule_suggestions` 计数，瞬时建议按项目保留在当前 Neovim 会话供 `:S2TMemory` 面板查看和预览（不持久化词形/正文，不自动写入规则）。
- 撤销/反馈：如实际命中为 `OPEN-CODE`，编辑回退会整段校验并暂停原规则一次、归因原规则/revision，不创建大小写别名；非法来源、额外前后缀、错误目标或断开的 UTF-8 范围不会暂停规则。
- 字典导入预览返回只读 `rule_suggestions`（标准词小写变体或显式别名），来源等于目标时不生成空操作规则；词典导入/应用不会写入或激活个人规则。

## 首字母拆分扩展（逐条确认）

需要支持 `memory split-preview` / `memory split-apply` 的 `s2t-memory`（协议仍为 v1、schema 仍为 6，`--version` 不变；可用 `s2t-memory memory split-preview --help` 确认二进制已包含该功能）。未升级旧二进制时插件不会收到 `split_suggestions`，也不主动发送 `split-preview`/`split-apply`，既有流程不受影响。

典型场景：已有**人工确认过的非自动晋升 `active` 个人规则** `Cmax -> DemoTerm`，ASR 输出 `C max`，用户手改为 `DemoTerm`。确认前 CLI 不会替用户扩展规则；确认后规则来源变为 `C max`（`match_mode=normalized`），覆盖大小写、全角、0–4 个横向空白和短横线变体，原连写是否继续覆盖以预览字段 `old_form_preserved` 及 `coverage_examples`/`not_covered_examples` 为准（`old_form_preserved` 为真且来源变化时，预览窗显示“原连写仍保留”）。

- **发现与学习行为**：开启 `cli_mode` 非 `off` 且 `learning_guard` 开启时，`analyze`/`learn` 返回只读 `split_suggestions`。CLI 在 `learn` 中会把已关联（以及歧义关联到多条候选规则）的拆分编辑从普通候选、正票观察和自动晋升中排除（`skipped.split_linked_existing_rule` 计数）。插件把 `learn` 的 `split_suggestions` 暂存为**仅当前 Neovim 会话、按项目隔离**的拆分候选（包括 `applicable=false` 的受阻/歧义项，日志只记数量，不落盘词形），在 `:S2TMemory` →「学习中」页展示原因与拟改来源；保存或拆分成功后自动清除对应规则的陈旧拆分候选。
- **确认窗手改即时预览**：`analyze` 的 `split_suggestions` 也进入手改候选并在列表中带 `[拆分]` 标记。按 `gr` 时插件不会走 `confirm add` 新建规则，而是按 `joined_source` + `target` 查找已有 `active` 规则：唯一匹配直接关联；匹配多条时弹出列表由用户显式选择（含“跳过”）；无匹配时提示跳过。若同一次手改同时有普通候选与拆分候选，`gr` 会先让用户选择预览哪一类。
- **拆分确认窗口**（`memory_split_preview`）：
  - 展示 `当前规则` 与 `拟改为`（扩展固定 `normalized`，恢复为原模式）、会替换/未覆盖示例、阻碍项 `blockers`、冲突与样本前后命中数；界面不明文展示令牌，令牌仅绑定在提交参数中。
  - 仅当 `applicable=true`、`blockers` 为空且存在非空 `preview_token` 时允许按 `s` 提交；加载预览期间和提交期间禁用重复保存。提交使用预览返回的最新 `expected_revision`、`preview_token` 和 `db_generation` 调用 `split-apply`，**永不携带冲突强制覆盖**。
  - 版本/代次/令牌过期或新冲突（`stale_generation`/`revision_mismatch`/`stale_suggestion`/`preview_required`/`conflict`/`duplicate`/`suppressed` 等）整笔回滚零写入，插件只刷新预览交用户重新确认，绝不自动重试写入；超时/进程不可用/响应异常标为结果未知，提示到管理面板复核，不自动重试。
  - `q` / `Esc` 取消零写入。`j`/`k` 在多条拆分候选间切换并重新预览。
- **反向恢复**：每次 `split-apply` 返回的 `reverse` 描述符只保存在当前会话内存中（按规则保留最近一次，最多 32 条规则，不写日志、不落盘）。可按 `u`（「已生效」页选中规则）或 `:S2TMemory split-restore` 选择并走同一套只读 `split-preview --restore` → 按 `s` → `split-apply --restore` 确认流程恢复；恢复以更高 `revision` 写回原 `source`/`match_mode`，不回退版本号、不复活已暂停规则。跨会话恢复可从 `:S2TMemory split-apply` 输出保存的反向描述 JSON 手动传入 `--restore`（或手动 `memory edit`）。
- **管理面板按键**：「已生效」页 `x` 打开当前规则的拆分扩展预览，`u` 反向恢复本会话记录的最近拆分；「学习中」页选中拆分候选按 `Enter`（或 `x`）打开只读预览（受阻项同样可预览查看 blockers 但不能提交；歧义无单一 `rule_id` 时列出 `candidate_rule_ids` 供用户显式选择）。

拆分相关子命令：

- `:S2TMemory split-preview (--id ID|--restore JSON) [--text TEXT]`：只读预览并格式化显示规则前后来源/模式、覆盖示例、阻碍与冲突、样本命中数及可用令牌；`applicable=false` 时明确提示不可提交。
- `:S2TMemory split-apply (--id ID --expected-revision N|--restore JSON) --preview-token T [--db-generation G] [--yes]`：先在本地校验必填令牌、版本与 `--restore` JSON 结构，未带 `--yes` 时弹出交互确认，提交成功后展示规则变化并输出反向描述 JSON（同时暂存到本会话恢复列表）。`--id` 与 `--restore` 互斥，拒绝多余或未知参数。
- `:S2TMemory split-restore [--restore JSON]`：Nvim 侧交互便利入口（非 CLI 原生参数）。带 `--restore` 时直接打开该描述符的拆分恢复预览窗；不带时列出本会话暂存的反向描述供选择，确认后才写入。

## 确认窗替换对照（默认展开）

确认窗会按正文顺序列出本轮所有有效命中：`active` 的自动替换标为 `已替换 N 处`，只读建议标为 `建议 M 条 · 未应用`；每条单列“原词 → 新词”、序号、来源（个人规则/项目词库/文档术语/会话词表等）。没有命中或建议时不创建列表窗口，把空间留给正文。

正文用内联标记 `[1]`/`S1` 与列表对应（虚文本，不写入缓冲区内容，因此复制、历史和投递逐字节不变），不依赖颜色也能靠序号和文字辨认。列表是独立只读浮窗；`gm` 进入核对、`gz` 临时展开/收起（只影响当前确认窗）。列表选中时同步定位正文；正文移动到命中位置时标出对应行。

| 位置 | 按键 | 行为 |
|---|---|---|
| 正文 | `gm` | 进入核对，优先选光标下的命中，否则第一项 |
| 正文 | `r` | 光标位于命中时仅本次恢复该处（无需输入原词） |
| 正文 | `gr` | 打开手改候选规则预览 |
| 列表/核对 | `j` / `k` | 移动列表选择并定位正文 |
| 列表/核对 | `r` / `u` | 仅本次恢复/撤回恢复；恢复只影响本次发送 |
| 列表/核对 | `e` | 返回正文选中该词，按正常透明手改处理 |
| 列表/核对 | `d` | 单独确认停用规则：显示规则、当前正文是否变化；默认取消；停用立即生效，不改当前正文 |
| 列表/核对 | `Enter` / `Esc` | 回正文：保留当前定位 / 恢复进入前光标位置；均不发送 |
| 列表/核对 | `<C-s>` | 不填入、不发送 |
| 正文 | `gs` | 建议菜单（采纳一次/总是采纳/拒绝） |
| 正文 | `?` | 列出全部动作 |

“仅本次恢复”不会修改长期规则，也不会为该处产生保留票；撤回恢复会撤销这两项排除。若手改回原词或改为第三词，会作为真实手工编辑交给学习端判断（手改回原词可能暂停原规则）。命中在编辑、删除或无法定位后显示 `已编辑` 并禁用旧操作；原生 undo/redo 后重新核验位置。停用复用管理请求，因 CLI 的 `reject`/`disable` 只接受 ID，确认前后都会重新读取并核对版本，发现变化或结果不明时停止并提示复核，不自动重试。

只覆盖 `s2t-memory` 提供的命中与建议；静态术语、ASR 内部修订与 AI 润色没有相同归因，不会伪造为个人规则。整句对照不持久化。

## 手改候选与规则预览（gr）

人工编辑后插件按约 300 ms 合并停顿，对 ASR 阶段剔除工具改动（采纳建议、智能排版、仅本次恢复）后的快照异步调用只读 `analyze`；旧响应晚到或窗口已关闭时丢弃。可识别的词对显示为 `手改候选 N 条 · 未保存`；无法识别时说明原因，不从整句改写猜测规则。普通发送不等待分析。

`gr` 打开规则预览可核对并明确保存：

- `j`/`k` 切换候选；`m` 在 `精确` / `忽略大小写` / `规范化` 间切换并重新预览（新规则默认 `exact`，已有待审规则继承当前模式）。
- 显示 `会替换`/`未覆盖` 示例、冲突与风险、是否已绑定预览令牌；切换后等待期间禁用保存，旧令牌不能用于保存。
- `s` 明确保存：已有同词对 pending 规则走原子 `memory confirm approve`（带规则 ID/预期版本/预期词形/模式/所需 token）；新词走 `memory confirm add`（`state=active`）。冲突会先刷新并列出将被替代/停用的规则，再次确认后才带冲突确认写入；重复/版本变化/代次变化均刷新后交用户决定，不自动重试。
- `Esc` 返回确认窗；取消预览零写入。

显式保存成功的手改不再作为人工证据重复提交（实际写入失败仍按原手改学习）。若保存进行中立即发送，投递不等待写入，仅延后该次学习；成功后只排除唯一可定位的已保存手改，写入结果未知时跳过受影响阶段并提示到 `:S2TMemory` 复核。保存成功后即使取消发送，已写入的规则仍然存在。

发送后 `learn` 返回的瞬时建议（`rule_suggestions`/`enhanced_candidates`/`split_suggestions`）只保留在当前 Neovim 会话、按项目隔离，界面只提示候选数量与面板入口，不持久化词形；其中拆分候选在「学习中」页打开专用拆分预览，不走普通 `confirm add`。

## 建议展示与交互采纳（确认窗）

`correct` 返回的只读 `suggestions`（最多 3 条，来源可为个人/项目/文档/会话/技术/词库）会在确认窗列表中以 `建议 M 条 · 未应用` 与正文 `S1` 标记展示，不改变正文。按 `gs` 打开选择菜单，对每条建议可：

- **总是采纳（写入记忆规则）**：替换正文，并调用原子 `memory confirm add` 写入长期规则（携带 `db_generation` 与建议的 `related_rules`；失败会提示且正文保留为“仅本次”效果）。
- **仅本次采纳**：只替换正文，并刷新会话级临时词表（同一会话后续 `correct` 会带上该词对）。
- **拒绝该建议**：调用 `memory reject-suggestion` 事务性拒绝对应词对。

采纳（无论哪种）都会把该处改动从 `learn` 的人工编辑快照中排除，避免把已接受建议误学为人工纠正；正文已变化导致建议失效时会提示并忽略。可用 `memory.suggestions = false` 关闭展示。

## 记忆审核面板（无参 `:S2TMemory`）

无参执行 `:S2TMemory` 打开管理面板；`:S2TMemory help`、`--help` 仍显示原帮助，所有已有子命令保持原样。面板不自动初始化数据库：

- 按 `1`–`5` 切换 `待审核` / `已生效` / `学习中` / `冲突` / `统计`；`j`/`k` 移动；`q` 退出，`Esc` 先关闭证据区。
- 待审核页 `空格` 选择低风险 pending 项，`a` 展示批准清单并确认后走 `approve-batch`（逐项带预期版本，整批原子）；无选择时 `a` 批准当前项（`approve --expected-revision`）。同源不同目标不能混入批量。冲突/暂停项仅允许单独处理，批准前列出将停用/替代的相关规则并再次确认。
- `Enter` 查看只读证据（`explain --source`）；学习中的 ready 观察与当前会话瞬时建议 `Enter` 打开上面的规则预览。`r` 拒绝、`d` 停用当前规则均单独确认；CLI 只接受 ID 的写操作会在确认前后各读取一次核对版本，变化或结果不明时停止刷新，不自动重试（仍存在外部并发写入的窄窗口）。
- 空库显示“暂无数据”；未初始化提示需先 `:S2TMemory init`；查询失败显示错误码；都不自动建库。词形通过结构化参数传给 CLI，不拼接命令行，含空格和引号的词可直接查询。页面会提示审核会展示词形并可能按 CLI 规则停用冲突规则。

## 智能排版（确认窗）

确认窗按 `gf` 调用只读 `format` 命令预览智能排版（当前仅在汉字与完整拉丁术语/含字母数字型号交界插入空格），应用到可编辑正文并可用 `gu` 撤销。排版改动同样从 `learn` 快照排除，不写任何学习证据；`format` 不可用或库未就绪时保持关闭。可用 `memory.smart_format = false` 关闭。

## 项目 / 文档 / 会话上下文

`memory.context` 三个开关（默认全开）控制 `correct`/`learn` 请求携带的调用方上下文（CLI 不扫描项目文件，全部上下文由适配层提供）：

- `project`：按录音时工作目录向上找最近 `.git` 确定项目根，生成并持久映射不透明 `project_id`（存于 `stdpath("data")/s2t/memory-projects.json`，`0600`；不同根不复用 ID），用于本地会话词表分组。适配层本地生成的 `project_id` 默认不会发给 CLI；只有 CLI 明确确认项目已存在（例如 `correct` 响应带 `project_revision`）后，`correct`/`learn` 才在 `experience` 中携带 `project_id`（`project_revision` 会被缓存，遇到 `stale_suggestion` 自动丢弃）。若已发送的 `project_id` 被 CLI 以 `not_found` 拒绝，适配层会将其标记为未注册，去掉项目上下文（`project_enabled:false`）重试一次 `correct`；`learn` 同样只在项目已注册时携带 `project_id`（启用项目拒绝抑制）。
- `document`：从当前缓冲区提取 `document_terms`（最多 32 项）：`中文（Term）`/`Term（中文）` 成对形式给出 `alias → target`，高频拉丁/技术词作为 `target`；只作只读建议。
- `session`：维护会话级临时词表（随录音项目隔离、1800 秒闲置过期、最多 64 项 LRU），来源为确认窗采纳的建议；随 `correct` 请求发送，重启即清空。

## 数据存哪里

| 内容 | macOS 默认 | Linux 默认 |
|---|---|---|
| 记忆库 | `~/Library/Application Support/s2t-memory/memory.sqlite3` | `${XDG_DATA_HOME:-~/.local/share}/s2t-memory/memory.sqlite3` |
| 迁移备份 | 同目录 `memory.sqlite3.bak.v<旧版本>` | 同左 |
| 导出文件 | `memory export --output PATH` 指定（`0600`） | 同左 |
| S2T 配置 | `stdpath("data")/s2t/config.json`（本机 `~/.local/share/nvim/s2t/config.json`） | 同左 |
| S2T 日志 | `~/.local/share/nvim/s2t/logs/s2t.log`（由 `stdpath("data")` 推导） | 同左 |
| S2T 原有历史（独立） | `~/.local/share/nvim/s2t/history.json` | 同左 |

目录 `0700`，数据库/导出/备份 `0600`。记忆库独立于 `history.json` 与音频目录；清空记忆不会删除原有 ASR 历史，也不会复用历史回填。

路径优先级：CLI `--data-dir` > 环境变量 `S2T_MEMORY_DATA_DIR` > 平台默认。插件将 `memory.data_dir` 通过全局 `--data-dir` 传给 CLI；手动排查请使用同一路径（macOS 路径含空格需加引号）。插件默认 `memory.bin = "s2t-memory"`，因此默认安装位置 `~/.local/bin` 需在 PATH 中。

## 库里有什么

| 表 | 用途 |
|---|---|
| `rules` | `id, scope, source, target, state, origin, revision, created_at, updated_at, match_mode`；状态 `pending/active/paused/rejected/disabled`；`match_mode` 为 `exact/case_insensitive/normalized`，查询结果还可带推荐/覆盖/冲突字段 |
| `commits` | `event_id, utterance_id, committed_at`；一次录音终态只提交一次的去重记录 |
| `evidence` | `rule_id, utterance_id, kind, occurrences, stage, created_at`；`occurrences` 记同句次数但每个录音一行独立证据；`kind` 区分 `correction/reverted` |
| `meta` | `db_generation`；`memory clear` 会更换代次以隔离迟到事件 |
| `policy_state` / `rule_meta` / `observations` / `daily_stats` / `skip_daily` / `telemetry_daily` / `competitions` | schema 2 的自适应学习策略、确认/自动归属、按录音观察、按日汇总与竞争标记 |
| `feedback_daily` / `feedback_occurrences`、`observations.extra_hits` | schema 3 的反馈归因（`kept`/`reverted`/`competing`/`unknown`）与额外命中标记 |
| 项目词包、项目拒绝与导出授权 | schema 4；插件只在项目已注册时才随请求传入 `project_id`（见“项目 / 文档 / 会话上下文”），不管理项目词包 |
| 候选词库、版本、索引与热词授权 | schema 5；启用的个人/项目词库提供只读建议，经 `:S2TMemory dictionary` 管理 |
| `PRAGMA user_version` | schema 版本，当前 `6` |

不持久化完整句子、左右上下文、音频、目标参数或模型提示词；日志只记录长度/状态/错误码，不记录正文。未审/暂停项与相关证据、过期观察/竞争/反馈与窗口外汇总按 30 天清理，active 规则保留至用户删除，事件接收窗口 24 小时。schema 1–5 旧库不会被只读 `correct` 隐式迁移，需先执行 `memory init`（升级前生成 `memory.sqlite3.bak.v<旧版本>`；schema 5→6 为 `bak.v5`）。

## 第一次真实启用与看效果

1. 确认 `command -v s2t-memory` 和 `s2t-memory --version` 正常。
2. 先设 `"mode": "observe"`，重启 Neovim 或执行 `:S2TMemory init`。
3. 按正常流程语音输入并人工修改后确认；打开 `:S2TMemory review` 查看待审候选。
4. 用 `:S2TMemory approve <rule-id>` 或在 `:S2TMemory` 面板中批准后切 `"mode": "active"`，再次输入包含该术语的句子，确认显示被替换；确认窗列表默认展开 `原词 → 新词`，`highlight = true` 时正文高亮并用 `[1]` 等序号对应列表。
5. 只想验证不落地时，用独立临时 `--data-dir` 跑 `analyze`/`correct` 非敏感测试句，不使用真实个人样本目录。

## 查看与排查命令

Neovim：

```vim
:S2TMemory                         （无参：打开记忆审核面板）
:S2TMemory init
:S2TMemory review
:S2TMemory review --group-by-term
:S2TMemory list --state active
:S2TMemory list --state paused
:S2TMemory list
:S2TMemory approve ID [--confirm-conflict] [--expected-revision N] [--match-mode M] [--preview-token T]
:S2TMemory approve-batch ID@revision[@match_mode[@preview_token]] ... [--match-mode M] [--preview-token T] [--confirm-conflict]
:S2TMemory confirm add --db-generation G --source S --target T [--state active|pending] [--match-mode M] [--preview-token T] [--confirm-conflict] [--related ID@REV] [--yes]
:S2TMemory confirm approve --db-generation G --rule-id ID --expected-revision N --expected-source S --expected-target T [--match-mode M] [--preview-token T] [--confirm-conflict] [--related ID@REV] [--yes]
:S2TMemory preview --source S --target T [--match-mode M] [--text TEXT] [--rule-id ID]
:S2TMemory mode-preview --ids ID,... [--to-mode M] [--samples FILE.jsonl] [--details] [--output FILE]
:S2TMemory mode-apply --manifest FILE
:S2TMemory policy
:S2TMemory policy --mode shadow
:S2TMemory policy --mode auto --confirm-version dynamic-v2
:S2TMemory export-hotwords --output PATH
:S2TMemory dictionary import --input FILE --format txt|json --name NAME --scope personal|project [--project-id ID] [--source S --license L] [--apply --preview-token T]
:S2TMemory dictionary list --scope S [--project-id ID]
:S2TMemory dictionary show --name N --scope S [--project-id ID] [--version N]
:S2TMemory dictionary enable|disable --name N --scope S --expected-revision R [--project-id ID]
:S2TMemory dictionary rollback --name N --scope S --expected-revision R [--to-version V] [--project-id ID]
:S2TMemory dictionary delete --name N --scope S --expected-revision R [--project-id ID] （交互确认）
:S2TMemory dictionary allow-export|revoke-export --name N --scope S --expected-revision R --target T [--project-id ID] [--version N]
:S2TMemory split-preview --id ID [--text TEXT]  （或 --restore JSON）
:S2TMemory split-apply --id ID --expected-revision N --preview-token T [--yes]
:S2TMemory split-restore [--restore JSON]
:S2TMemory stats
:S2TMemory evaluate
:S2TMemory observations list [--show-words]
:S2TMemory explain --source WORD
```

- `review --group-by-term` 按目标词分组显示别名、独立票数、出现次数、天数、反馈与风险原因（暂停/冲突/竞争目标），不会自动批准。
- `approve-batch` 使用 `ID@revision` 形式（如 `r-1@2`），可附加 `@match_mode` 与 `@preview_token` 或使用 `--match-mode`/`--preview-token` 默认值；任何一项 revision 过期或冲突会整批回滚。插件把 stdin 中的 `items` 逐条携带 `match_mode`/`preview_token` 传给 CLI。
- `confirm` 是原子建议确认（对应 CLI `memory confirm`）：携带 `--db-generation` 与可选 `--related ID@REV`，`add` 需要 `--source/--target`（默认 `--state active`），`approve` 需要 `--rule-id/--expected-revision/--expected-source/--expected-target`；两者均可带 `--match-mode`/`--preview-token`（短词放宽模式必须带当前令牌）；未带 `--yes` 时先交互确认，任一校验失败（`stale_generation`/`stale_suggestion`/`suppressed`/`revision_mismatch`/`conflict`/`duplicate`）整笔拒绝零写入。它只用于用户明确发起的确认，正常语音流程不会自动调用。
- `policy` 只读查看当前模式；切换 `shadow`/`legacy` 可关闭自动晋升，`auto` 必须带 `--confirm-version dynamic-v2` 且同版本已有合格类别。`observe` 展示模式不改正文，但 `auto` 仍会更新存储规则。
- `stats` / `evaluate` / `observations list` / `explain` 为只读诊断命令，不创建或迁移数据库；`observations` 默认隐藏词形，需显式 `--show-words`。
- `export-hotwords` 只导出已明确确认且 `active` 的目标词，一行一个，文件 `0600`；不包含错误写法、计数或历史。
- `dictionary` 管理版本化候选词库：`import` 默认只读预览（差异、无效/重复/冲突计数与 `preview_token`），`--apply --preview-token` 在单事务内重验并写入新版本；`list/show` 只读；`enable/disable/rollback/delete` 需 `--expected-revision`（`delete` 需 `--yes` 或交互确认，清除全部版本、索引与导出授权）；`allow-export/revoke-export` 管理当前版本目标词的热词导出授权。项目词库必须带 `--project-id`。词库命中只作为只读建议（`origin_kind:"dictionary"`），不自动修改正文或生成规则。

CLI（与插件使用同一个数据目录）：

```bash
MEM="$HOME/Library/Application Support/s2t-memory"
s2t-memory --data-dir "$MEM" memory review
s2t-memory --data-dir "$MEM" memory review --group-by-term
s2t-memory --data-dir "$MEM" memory list --state active
s2t-memory --data-dir "$MEM" memory list --state pending
s2t-memory --data-dir "$MEM" memory list --state paused
s2t-memory --data-dir "$MEM" memory export --output "$HOME/Desktop/s2t-memory-rules.json"
s2t-memory --data-dir "$MEM" memory export-hotwords --output "$HOME/Desktop/s2t-hotwords.txt"
s2t-memory --data-dir "$MEM" memory policy
s2t-memory --data-dir "$MEM" memory preview --source "Open Code" --target Opencode --match-mode normalized --text "用OPEN-CODE写代码"
s2t-memory --data-dir "$MEM" memory mode-preview --ids <RULE_ID> --output manifest.json
s2t-memory --data-dir "$MEM" memory mode-apply --manifest manifest.json
s2t-memory --data-dir "$MEM" stats
s2t-memory --data-dir "$MEM" evaluate
s2t-memory --data-dir "$MEM" observations list
s2t-memory --data-dir "$MEM" explain --source Tmax
```

SQLite 只读查询：

```bash
DB="$HOME/Library/Application Support/s2t-memory/memory.sqlite3"
sqlite3 -readonly "$DB" "PRAGMA user_version;"
sqlite3 -readonly "$DB" "SELECT * FROM meta;"
sqlite3 -readonly "$DB" "SELECT id,state,origin,revision,match_mode,source,target,created_at,updated_at FROM rules ORDER BY created_at DESC;"
sqlite3 -readonly "$DB" "SELECT r.source,r.target,e.utterance_id,e.kind,e.occurrences,e.stage,e.created_at FROM evidence e JOIN rules r ON r.id=e.rule_id ORDER BY e.created_at DESC LIMIT 50;"
sqlite3 -readonly "$DB" "SELECT event_id,utterance_id,committed_at FROM commits ORDER BY committed_at DESC LIMIT 20;"
```

手动验证替换（不写库）：

```bash
MEM="$HOME/Library/Application Support/s2t-memory"
printf '%s\n' '{"v":1,"mode":"suggest","text":"用牛维姆打开"}' |
  s2t-memory --data-dir "$MEM" correct --enhance unicode,pinyin,spelling
printf '%s\n' '{"v":1,"mode":"protect","text":"用牛维姆打开"}' |
  s2t-memory --data-dir "$MEM" correct
printf '%s\n' '{"v":1,"mode":"suggest","text":"用牛维姆打开","observe":true}' |
  s2t-memory --data-dir "$MEM" correct
# 显式原子确认（示例；db_generation 来自 memory init/correct）
printf '%s\n' '{"v":1,"db_generation":"<G>","action":"add","source":"兰途","target":"BlueMap","state":"active"}' |
  s2t-memory --data-dir "$MEM" memory confirm
```

手动查看分析（不需要数据库）：

```bash
printf '%s\n' '{"v":1,"before":"用牛维姆。","after":"用Neovim。","applied":[]}' |
  s2t-memory analyze
```

## 常见现象与错误码

- `not_ready`：未初始化或 `memory.data_dir` 与 `--data-dir` 不一致；执行 `:S2TMemory init` 后重试。
- `timeout` / `cli_unavailable` / `cli_failed` / `invalid_response`：`correct` 回退原文并丢弃迟到返回，编辑不受影响；检查 PATH/`memory.bin`/协议版本与耗时。
- `db_corrupt` / `schema_too_new` / `migration_failed`：停止写入，按 `s2t-memory` 仓库 `docs/operations.md` §2 备份恢复/升级二进制；`correct` 仍回退原文。
- `stale_generation`：事件属于 `memory clear` 之前旧代次，被隔离属预期；`stale_event`：录音超过 24 小时窗口。
- `conflict`：同一 `source` 已有另一条 active；在 `:S2TMemory review` 核对后用 `--confirm-conflict` 明确切换或先禁用旧规则。
- `policy_not_evaluated` / `confirmation_required` / `policy_version_mismatch`：`auto` 策略需要同版本至少一个合格类别并显式 `--confirm-version dynamic-v2`；非法模式返回 `invalid_policy_mode`。
- `revision_mismatch`：批量批准或带预期版本批准时规则 revision 已变化；整批未写入，重新读取审核列表后再确认。
- `stale_generation`：`memory confirm` 携带的库代次已过期（例如 `memory clear` 之后）；`stale_suggestion`：关联规则或建议规则 revision/词形已变化；`suppressed`：词对处于 rejected/disabled/paused 抑制；`duplicate`：规则已存在。以上均零写入。
- `bad_arguments`：`--enhance` 含未知/未编译项（或 CLI 参数非法）；插件按故障降级回退原文，不改库。
- `preview_required` / `stale_suggestion` / `invalid_rule`：短词放宽模式缺少或过期预览令牌，或来源/模式非法；零写入，重新执行 `:S2TMemory preview` 后使用新令牌。`mode-apply` 的 `stale_generation`/`revision_mismatch`/`conflict`/`stale_suggestion` 均整笔回滚。
- `learn` 响应中的 `conflicts` 为明确竞争提示数；`feedback` 为本次写入的保底反馈类别计数（`kept`/`reverted`/`competing`/`unknown`）。精确改回 active revision 会立即暂停规则并写 `reverted` 反馈，不创建反向规则。
- 新规则首次只在 `pending`；单字素（如 `狗 → Go`）、保护原因、英译英、标识符子串（`Go` 不匹配 `Google`）、路径/命令/参数/URL/密钥片段不会自动替换。
- 回滚：将 `memory.mode` 改回 `off` 并重启，保留原历史；单个模式误改可用 `mode-apply` 返回的 `reverse_manifest` 恢复旧模式；回退旧二进制前先停写并保留当前库，再在独立目录恢复匹配备份 `memory.sqlite3.bak.v5`（`0600`），不要把 schema 6 库交给旧二进制写入。
