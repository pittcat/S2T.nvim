# Claude Code 真机验证 transcript 脱敏节选

运行编号：`20261217-011917`。原始 transcript JSONL、音频文件与 hub 状态不纳入仓库，已随测试临时目录清理；以下只摘录验证相关的用户/助手角色与来源元数据。

- V1（目标 B，session `b88f0f11...`；对照 A `e71577b1...`，Codex control 0 条用户消息）：
  - 新增用户消息（1 条，role=`user`，origin=`{"kind":"plugin","name":"s2t-claude-receiver","asUser":true}`）：
    `请只回复本会话的测试代号后接数字5286，不调用工具。`
  - 助手回复（1 条，role=`assistant`）：`白鹿-845286`
  - 预览等待期间目标/对照/Codex 计数均未变化；确认后仅目标新增 1 条用户消息与 1 条助手回复。
- V4（tab1 默认 A `e71577b1...`，临时选 B `b88f0f11...`；反向 tab2 默认 B，临时选 A；真实 DeepSeek 润色）：
  - forward：B 新增用户消息 `请只回复本会话的测试代号，后接数字4739，不调用工具。`，与 polish 结果逐字一致；A 无变化；助手回复 `白鹿-844739`。
  - reverse：A 新增用户消息 `请只回复本会话的测试代号，后接数字4739，不调用工具。`，与 polish 结果逐字一致；B 无变化；助手回复 `青松-86 4739`。
  - 两次临时切换期间默认绑定均未改变；下一次预览仍默认各自原绑定（A / B）。
- V6（目标 A `e71577b1...`，多行正文快速两次 Enter）：
  - 仅 1 条新增用户消息，正文逐字等于多行确认文本（含空行、代码块、`END-V6` 标记）。
  - 助手回复：`青松-86 8642\n```txt\nline A\nline B\n```\nEND-V6`。
  - 成功后 preview 日志仅新增目标 A 的一次 `visible=true, flashed=true`。
- V8 busy（目标 D `86a727b1...`）：忙碌回合新增 1 条用户消息、1 条助手回复；两次确认尝试均以 `busy` 明确拒绝，正文保留且草稿中不存在尝试文本。
- V9 lost receipt（目标 F `50b54d59...`）：只写入 1 条用户消息（`V9 回执丢失测试：请只回复 OK，不调用工具。`）；控制端收到 `status=unknown, definite=false, code=receipt_lost` 后未再派发、未重复写入；编辑正文后才解除未知锁定。
