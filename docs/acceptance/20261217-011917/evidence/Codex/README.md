# Codex CLI 0.177.4 阻塞证据（本轮复核）

本轮（`20261217-011917`）未发现 Codex 的既有会话安全接收接口，记录如下：

- 环境与协议检查：`docs/acceptance/20261216-225749/evidence/codex-schema-check.txt`（app-server v2 schema 无 composer/draft 字段）、`codex-live-probe-timeline.txt`（隔离 `CODEX_HOME` TUI/daemon 0.177.4 走查）、`docs/cmux-compatibility.md` 的 Codex 表。
- 本轮额外排查：`codex plugin` 仅管理 marketplace；`plugins`/`hooks` 稳定特性只提供生命周期 hooks，无 composer 读写/填充/提交；`tui_extensions_statusline` 实验特性未启用且状态 provider 仅为只读 MCP `resources/read`（`com.openai/codex-statusline-state`）；app-server 无草稿/填充通知；`--remote`/自建客户端只能新建会话，不符合 KTD2。
- `codex queue` 仍不满足 R6：已有未发送草稿时排队消息仍会开启并完成新轮次，且无动作完成回执。
- 因此 Codex 的 V1–V10 真机验收全部记为 **阻塞**；未伪造通过，也未使用裸终端写入/模拟键盘替代。

上游所需能力见 `docs/cmux-compatibility.md` 的 Codex 节。
