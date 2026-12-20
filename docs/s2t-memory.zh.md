# S2T.nvim 个人术语记忆（s2t-memory）

本页说明启用、数据位置、查看效果和排查。完整协议与存储细节见 `s2t-memory` 仓库的 `README.md`、`docs/operations.md`、`docs/protocol-v1.md`。

## 默认状态

- 默认 `memory.mode = "off"`：不启动 `s2t-memory` 子进程，不改变原有转写/润色/确认/投递流程。
- 默认不会创建本地数据库；只有显式启用 `observe`/`active` 后重启 Neovim，或手动执行 `:S2TMemory init`（等价 `s2t-memory memory init`）才创建目录与库。
- 测试使用隔离临时目录，不触碰默认数据目录。

## 安装与配置

CLI 二进制需在 PATH 中，或把 `memory.bin` 配成绝对路径：

```bash
cargo build --release --locked -p memory-cli --bin s2t-memory   # 在 s2t-memory 仓库执行
install -m 0755 target/release/s2t-memory ~/.local/bin/s2t-memory
s2t-memory --version   # 0.1.0 (protocol 1, schema 2)
```

在 S2T 配置文件（默认 `stdpath("data")/s2t/config.json`；本机 macOS Neovim 实测为 `~/.local/share/nvim/s2t/config.json`）加入：

```json
{
  "memory": {
    "mode": "off",
    "bin": "s2t-memory",
    "data_dir": "~/Library/Application Support/s2t-memory",
    "timeout_ms": 100,
    "learn_timeout_ms": 2000,
    "manage_timeout_ms": 5000,
    "highlight": true
  }
}
```

`mode`：`off`（默认）| `observe`（只收集待审项，永不改展示文本）| `active`（应用已批准规则，可选高亮）。

注意：用户批准的纠错文字可能随既有润色或投递流程发送；首次启用时需知悉。`active` 下会跳过内置 `terms.correct`，避免内置规则二次覆盖已批准术语。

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
| `rules` | `id, scope, source, target, state, origin, revision, created_at, updated_at`；状态 `pending/active/paused/rejected/disabled` |
| `commits` | `event_id, utterance_id, committed_at`；一次录音终态只提交一次的去重记录 |
| `evidence` | `rule_id, utterance_id, kind, occurrences, stage, created_at`；`occurrences` 记同句次数但每个录音一行独立证据；`kind` 区分 `correction/reverted` |
| `meta` | `db_generation`；`memory clear` 会更换代次以隔离迟到事件 |
| `policy_state` / `rule_meta` / `observations` / `daily_stats` / `skip_daily` / `telemetry_daily` / `competitions` | schema 2 的自适应学习策略、确认/自动归属、按录音观察、按日汇总与竞争标记 |
| `PRAGMA user_version` | schema 版本，当前 `2` |

不持久化完整句子、左右上下文、音频、目标参数或模型提示词；日志只记录长度/状态/错误码，不记录正文。未审/暂停项与相关证据 30 天清理，active 规则保留至用户删除，事件接收窗口 24 小时。

## 第一次真实启用与看效果

1. 确认 `command -v s2t-memory` 和 `s2t-memory --version` 正常。
2. 先设 `"mode": "observe"`，重启 Neovim 或执行 `:S2TMemory init`。
3. 按正常流程语音输入并人工修改后确认；打开 `:S2TMemory review` 查看待审候选。
4. 用 `:S2TMemory approve <rule-id>` 批准后切 `"mode": "active"`，再次输入包含该术语的句子，确认显示被替换。`highlight = true` 时确认窗高亮命中范围并在行尾显示 `← 原别名`。
5. 只想验证不落地时，用独立临时 `--data-dir` 跑 `analyze`/`correct` 非敏感测试句，不使用真实个人样本目录。

## 查看与排查命令

Neovim：

```vim
:S2TMemory init
:S2TMemory review
:S2TMemory list --state active
:S2TMemory list --state paused
:S2TMemory list
```

CLI（与插件使用同一个数据目录）：

```bash
MEM="$HOME/Library/Application Support/s2t-memory"
s2t-memory --data-dir "$MEM" memory review
s2t-memory --data-dir "$MEM" memory list --state active
s2t-memory --data-dir "$MEM" memory list --state pending
s2t-memory --data-dir "$MEM" memory list --state paused
s2t-memory --data-dir "$MEM" memory export --output "$HOME/Desktop/s2t-memory-rules.json"
```

SQLite 只读查询：

```bash
DB="$HOME/Library/Application Support/s2t-memory/memory.sqlite3"
sqlite3 -readonly "$DB" "PRAGMA user_version;"
sqlite3 -readonly "$DB" "SELECT * FROM meta;"
sqlite3 -readonly "$DB" "SELECT id,state,origin,revision,source,target,created_at,updated_at FROM rules ORDER BY created_at DESC;"
sqlite3 -readonly "$DB" "SELECT r.source,r.target,e.utterance_id,e.kind,e.occurrences,e.stage,e.created_at FROM evidence e JOIN rules r ON r.id=e.rule_id ORDER BY e.created_at DESC LIMIT 50;"
sqlite3 -readonly "$DB" "SELECT event_id,utterance_id,committed_at FROM commits ORDER BY committed_at DESC LIMIT 20;"
```

手动验证替换（不写库）：

```bash
MEM="$HOME/Library/Application Support/s2t-memory"
printf '%s\n' '{"v":1,"text":"用牛维姆打开"}' |
  s2t-memory --data-dir "$MEM" correct
printf '%s\n' '{"v":1,"text":"用牛维姆打开","observe":true}' |
  s2t-memory --data-dir "$MEM" correct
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
- 新规则首次只在 `pending`；单字素（如 `狗 → Go`）、保护原因、英译英、标识符子串（`Go` 不匹配 `Google`）、路径/命令/参数/URL/密钥片段不会自动替换。
- 回滚：将 `memory.mode` 改回 `off` 并重启，保留原历史；需要恢复旧库时先保存当前目录，再按匹配版本备份恢复 `memory.sqlite3`，不要把高 schema 库交给旧二进制写入。
