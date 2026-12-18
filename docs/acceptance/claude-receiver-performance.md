# Claude 接收端生命周期与性能测量报告

- 测量日期：2026-12-18（上海时间，23:18–23:26 CST）
- 代码状态：基于提交 `ea0741d` 的工作区改动（本轮 U1–U7 实现尚未提交）
- 环境：`macOS-15.7.3-arm64`，Neovim `v0.13.0`，Python `3.14.7`，Go `go1.26.1 darwin/arm64`，
  Node `v24.22.1`，Claude Code `2.1.352 (Claude Code)`，cmux `0.62.2`
- 测量工具：`tests/bench/receiver.py`；负载由独立 OS 进程夹具 `tests/fixtures/claude_session.py`
  提供（真实 PID/会话登记/`lsof`/`ps` 身份 + 协议请求），**不是** 10 个真实 Claude 进程。
- 原始结果与测试日志：`docs/acceptance/20261218-receiver-performance/evidence/`（`original.json`、`python-v2.json`、`go-v2.json`、`churn-python0.json`、`churn-go0.json`、`offline-tests-full.log`、`claude-install-real-hook.log`）。

## 1. 方法、实际参数与偏差

`tests/bench/receiver.py` 对每个会话数组合启动一个全新 Hub，测量：

- **启动阶段**：Hub 从进程启动到 `/health` 就绪的毫秒数，以及全部模拟会话完成注册的毫秒数。
- **空闲阶段**：预热结束后每秒采样一次 Hub 进程树 RSS（`ps -o rss=`）与累计 CPU 时间
  （`ps -o time=`），用累计 CPU 差除以墙钟时间得到单核百分比，并从各模拟会话 stats 文件统计
  请求速率；分别测试 0、1、10 个会话。
- **投递阶段**：轮换 10 个目标，`fill` 与 `submit` 各 100 次；延迟口径为控制端发出
  `/request` 到收到匹配成功回执的墙钟毫秒，按最近秩统计 P95；任何丢失、重复或非匹配回执
  计入失败（本轮所有配置 `errors=0`）。
- **会话开关阶段（churn）**：在 20 秒内反复拉起/杀死短生命周期会话（约 47–48 个），
  等待清理周期后查询 `/status` 的残留会话数，并采样 RSS/文件描述符/线程。

**实际执行参数**（受本轮会话时间限制，短于 Verification Contract 的完整口径）：

| 项 | 完整口径 | 本轮实际 |
|---|---|---|
| 会话数 | 0 / 1 / 10 | 0 / 1 / 10 |
| 预热 | 60 秒 | 5 秒 |
| 空闲采样 | 10 分钟、每秒 | 30 秒、每秒 |
| 独立重复轮数 | 3 轮 | 1 轮 |
| 每动作投递 | ≥100 次（每轮） | 100 次（fill、submit 各 100） |
| 会话反复开关 | 1 小时 | 20 秒（无主会话的干净 churn 组） |
| 负载 | 真实 10 Claude 会话 + 真机 cmux | 独立模拟会话进程（仅服务端成本，无 Claude 进程增量） |
| 控制端延迟 | Lua 发出 | Python 回环控制客户端（见 §5 限制） |

**结论边界**：本轮数据足以比较协议优化前后与 Python/Go 服务端成本、验证语义和稳定性，
但未满足“真机十会话 + 3 轮长采样 + Lua 口径 + 1 小时 churn”的全部切换前提。按计划的
停止条件（“缺少真机证据或未达性能目标时保留 Python 路径，暂停默认切换”），**默认后端
继续保持 `python`**；Go 的临时测量结果与建议见 §4。

## 2. Success Criteria 对照

| 验收项 | 目标 | Python 原版（v1 短轮询） | Python 优化（v2 长轮询） | Go（v2，同协议） | 判定 |
|---|---|---|---|---|---|
| 日常手动启动服务 | 0 次 | 需手动 setup/serve | 按需自动启动；`tests/integration/receiver_manager.lua` 验证 | 同左 | 自动化结构验证通过；真实十会话日志未覆盖 |
| Hub 数量 | 1 个 | 单实例锁已加 | `two_neovim_shared_hub` 两独立 Neovim 同 PID，关闭先启动者后仍可用；真实两 Claude 会话共享同一 Hub | 同左（同一锁/协议） | 自动化通过；真实“两编辑器 + 十会话”矩阵未执行 |
| Hub RSS（10 会话稳态最大值） | ≤ 15,000,000 B | 30,851,072 B | 31,703,040 B（中位 23,478,272） | **14,139,392 B**（中位 13,803,520） | Go 本轮通过（仅 1 轮 30 秒）；Python 未达标 |
| Hub 空闲 CPU（10 会话） | ≤ 0.5% | 4.306% | 0.517% | **0.481%** | Go 本轮以边界值通过；Python 未达标；需多轮复核 |
| 投递延迟 P95 | ≤ 100 ms | fill 161.34 / submit 158.24 ms | fill 12.06 / submit 9.98 ms | **fill 11.04 / submit 9.50 ms** | Python/Go 通过（Python 控制客户端口径） |

> 说明：RSS 采样中 macOS 会在空闲期回收共享库页，短预热 5 秒下前几次采样包含启动后尚未
> 回收的页（例如 Python 优化 0 会话最大值 33 MB、稳态 10 MB）；这进一步说明完整 60 秒预热
> 的 3 轮复测是必要前提。Go 10 会话 30 次采样范围 10.58–14.14 MB，最大值为上表口径值。

## 3. 三个阶段测量数据

### 3.1 Python 原版 Hub 基线（`HEAD:lua/s2t/output/claude_receiver_hub.py`，v1 150ms 短轮询）

| 会话数 | Hub 就绪 ms | 会话注册 ms | 空闲 RSS 中位/最大 (B) | CPU % | 请求数/秒 | 每会话请求/秒 | fill P95 ms | submit P95 ms | 失败 |
|---|---|---|---|---|---|---|---|---|
| 0 | 75.1 | 0.0 | 28,295,168 / 28,295,168 | 0.064 | 0.000 | — | — | — | — |
| 1 | 76.4 | 590.2 | 29,032,448 / 29,032,448 | 0.641 | 6.441 | 6.441 | 160.32 | 162.73 | 0 |
| 10 | 73.6 | 676.1 | 30,826,496 / 30,851,072 | 4.306 | 63.757 | 6.376 | 161.34 | 158.24 | 0 |

投递阶段各 100 次：10 会话 fill P50 142.60 / max 246.89 ms，submit P50 91.75 / max 163.08 ms。

### 3.2 优化 Python Hub（协议 v2 签名 + 长轮询 + 条件变量唤醒）

| 会话数 | Hub 就绪 ms | 会话注册 ms | 空闲 RSS 中位/最大 (B) | CPU % | 请求数/秒 | 每会话请求/秒 | fill P95 ms | submit P95 ms | 失败 |
|---|---|---|---|---|---|---|---|---|
| 0 | 78.3 | 0.0 | 10,420,224 / 33,062,912 | 0.064 | 0.000 | — | — | — | — |
| 1 | 96.9 | 582.8 | 33,783,808 / 33,882,112 | 0.193 | 0.096 | 0.096 | 10.71 | 13.18 | 0 |
| 10 | 96.8 | 699.0 | 23,478,272 / 31,703,040 | 0.517 | 0.679 | 0.068 | 12.06 | 9.98 | 0 |

投递阶段各 100 次：10 会话 fill P50 8.73 / max 14.94 ms，submit P50 8.02 / max 12.56 ms；
首次投递 fill 9.44 ms、submit 7.28 ms。相对原版，10 会话每秒请求数约由 63.76 降至 0.679
（约 94 倍下降），投递 P95 约由 161 ms 降至 10–12 ms。

### 3.3 Go Hub（协议 v2）

| 会话数 | Hub 就绪 ms | 会话注册 ms | 空闲 RSS 中位/最大 (B) | CPU % | 请求数/秒 | 每会话请求/秒 | fill P95 ms | submit P95 ms | 失败 |
|---|---|---|---|---|---|---|---|---|
| 0 | 590.3† | 0.0 | 4,898,816 / 9,732,096 | 0.000 | 0.000 | — | — | — | — |
| 1 | 26.6 | 602.2 | 8,404,992 / 10,518,528 | 0.096 | 0.096 | 0.096 | 9.39 | 10.70 | 0 |
| 10 | 21.9 | 739.3 | 13,803,520 / 14,139,392 | 0.481 | 0.898 | 0.090 | 11.04 | 9.50 | 0 |

† 0 会话首次就绪 590 ms 为单次离群值；同二进制随后 1/10 会话与 churn 启动为 22–29 ms，未复现。

投递阶段各 100 次：10 会话 fill P50 8.06 / max 17.54 ms，submit P50 7.64 / max 11.35 ms；
首次投递 fill 12.07 ms、submit 6.88 ms。Go 空闲 CPU 10 会话累计 0.15 s / 31.18 s = 0.481%，
贴近 0.5% 阈值，判定需完整多轮复核。

### 3.4 会话反复开关（20 秒 churn，无主会话组）

| 后端 | 拉起短会话数 | 结算后残留会话 | RSS 采样 (B) | 文件描述符 | 线程 |
|---|---|---|---|---|---|
| Python v2 | 47 | 0 | 23,494,656 | 35 | 3 |
| Go | 48 | 0 | 15,237,120 | 11 | 12 |

20 秒内无残留会话；样本仅单次采样（无 1 小时趋势），文件描述符/线程数按单点记录，不构成
长期泄漏结论。协议层另有 `tests/integration/hub_contract.py` 对 Python/Go 均验证退出/过期
会话在清理周期后消失。

## 4. 协议、安全与正确性证据

本轮全部自动化命令通过（见 §5 复现）：

- `hub_contract.py` 对 Python 与 Go 运行同一组黑盒向量并全部通过：健康挑战证明/不泄露密钥、
  错误/重放/过期/篡改认证、target 错配与错会话回执隔离、重复/迟到回执不能完成其他请求、
  领取前超时 `target_timeout` 与领取后丢回执 `receipt_lost` 区分、长轮询仅唤醒被选中会话
  （10 等待者）、任务早于等待只领取一次、重复等待 409、省略 wait 的旧客户端立即返回、
  清理/过期、drain/重启无重放、单实例锁/锁冲突/端口占用/状态损坏/权限不安全不覆盖凭据、
  并发 setup、legacy 显式兼容混用。
- `plugin_js.py` 对渲染后的 `receiver.js` 全部通过：签名线缆无 bootstrap/control 长期密钥、
  长轮询 fill/submit、草稿保护 `draft_present`、忙碌 `busy`、Hub 离线指数退避（2 秒内 2–8 次
  尝试且间隔增长）后自动注册、悬挂服务端 4 秒超时后底层连接结束且 `max_open <= 1`、
  非 cmux 收到 403 后仅一次注册请求即停止重试。
- `receiver_manager.lua` 全部通过：禁用集成零启动/零网络、状态损坏/权限/旧协议/未知监听者/
  旧版 Hub/身份不匹配/端口冲突诊断、两个独立 Neovim 共享单 PID 且先关闭者退出后另一方仍
  可用、端到端投递与会话清理、Go 缺失/架构不符回退 Python、Python → Go → Python 切换时
  阻止新投递且真实模拟插件自动重新注册、旧正文仅投递一次不重放、Go 版本不兼容切换失败恢复
  Python、手动实例不自动停止。
- `go test -race ./...` 通过（认证/健康证明、10 并发会话长轮询唤醒隔离、超时分类、并发
  control/result 隔离、drain、锁/状态校验等，-race 无数据竞争报告）。
- `claude_install.py` CLI 契约与真实 hook E2E 全部通过：隔离 `CLAUDE_CONFIG_DIR` 一次性
  用户级安装、`claude plugin validate` 校验、权限收紧至 `0700/0600`、重复安装幂等、手动
  `--plugin-dir` 副本保留、凭据轮换停止自管 Hub 且旧令牌在新 Hub 失效、用户取消/策略限制
  回滚且保留无关设置、卸载只移除本插件/本地 marketplace；真实 Claude Code 2.1.352 在隔离
  配置下以普通 `claude`（无 `--plugin-dir`）跨两个项目注册到同一 Hub，Hub 后启动时自动退避
  恢复注册，未加载插件会话保持未注册并在 Lua 就绪诊断中显示“未注册/下一步”，真实 TUI 草稿
  填入可见，非 cmux 启动未注册。
- 协议/安全细节见 `docs/claude-receiver-protocol.md`：control token 只在 `0600` 状态文件；
  插件副本只含 URL 与 bootstrap；HMAC-SHA256 请求不直传长期密钥；`/health` 挑战证明；Lua
  在同连接 `100 Continue` 证明通过后才写入正文（端口易主替代进程拿不到正文/长期密钥，测试
  `claude_adapter.lua` 断言替换监听者未收到正文）；`/status` 只读且无正文/令牌。

### AE1 / AE2 / AE3 证据对应

| 验收例 | 自动化证据 | 边界 |
|---|---|---|
| AE1 共享 Hub / 关闭一个编辑器不中断 | `receiver_manager.lua` 两个独立 Neovim 并发冷启动同 PID、关闭先启动者后另一方 `started=false` 同 PID 可用；真实 E2E 两个项目 Claude 会话同 Hub | 未做两个真实 Neovim UI 与十个真实 Claude 会话同时查目标的真机矩阵 |
| AE2 同窗口重启旧绑定失效与原文保留 | `target.lua` 就绪分类 `session_replaced`/`identity_stale`、刷新乱序不覆盖新绑定；`confirm.lua` 忙/草稿/隐藏均保留原文不重试；真实 E2E 未加载插件会话就绪为 `unregistered` 且带下一步 | 真机同窗口重启 Claude 的 Lua 接线由自动化和历史真机 V7 组合覆盖，本轮未重复真机 V7 |
| AE3 提交后回执中断结果未知不重发 | `hub_contract.py` 领取后丢回执 `receipt_lost`、迟到/重复回执不能完成其他请求、重启后旧凭据失效且无正文重放；`receiver_manager.lua` Python→Go→Python 切换后已投递文本计数仍为 1 | 故障注入为协议层模拟，未做真实 Claude TUI 丢回执矩阵 |

## 5. 限制、未覆盖项与后端决定

1. **未执行完整测量协议**：3 轮独立重复、60 秒预热/10 分钟采样、1 小时 churn 和真机
   十会话 Claude 增量对比未运行；本轮为单轮 5s/30s、20s churn、模拟会话进程。RSS 短预热下
   观察到 macOS 共享页回收导致的阶跃，完整预热后需复核 Python/Go 峰值。
2. **延迟口径**：上表延迟为 Python 回环控制客户端测量（`/request` 到匹配回执），不是从
   Lua 发出。Lua 路径在 `claude_adapter.lua` 与真实 TUI 草稿填入中观察到成功回执（本地回环
   ~15 ms 级）；正式切换前应按 Verification Contract 用 Lua 驱动重复测量并单列冷启动/重连。
3. **真实 Claude 进程增量**：本轮测量仅覆盖 Hub 进程树 RSS/CPU；未对 10 个真实 Claude
   进程开启/关闭插件做增量对照，也未在专用真实 cmux 工作区重复 10 会话矩阵。真实
   `claude_install.py` 使用隔离配置、临时项目、tmux 与显式 `CMUX_*` 环境标识，不操作既有
   Agent 会话，且不提交模型请求（只验证 hook 注册与草稿填入）。
4. **`--resume` 会话**：真实 TUI 自动化覆盖了普通启动与 Hub 故障恢复；`--resume` 需要已持久化
   的模型会话记录，本轮未触发模型请求，故未在真实 TUI 中单独自动化验证（同一 `session.start`
   hook 路径，插件安装为持久用户作用域）。建议维护者真机矩阵中补测。
5. **默认后端决定**：尽管 Go 本轮 RSS/CPU/P95 临时数据满足最终目标且协议向量与 `-race`
   全通过，仍按“开发者交付报告、维护者决定默认切换”与停止条件**保留默认 `python`**。
   建议维护者在运行完整 3 轮真机矩阵、Lua 延迟与 1 小时 churn 均满足后，再将
   `lua/s2t/config/defaults.lua` 的 `backend` 默认值切为 `"go"`；Python 优化版当前 RSS
   未达 15 MB，不能作为最终达标默认路径。回退路径 `fallback_to_python=true` 与显式
   `switch_backend` 已验证可用且不重放正文。
6. **Codex 不在范围**：仍阻塞，未验证、未标为兼容。

## 6. 复现命令

```sh
# 完整实现回归（含 Python/Go 黑盒、插件 JS、安装 CLI、receiver_manager、Go race）
nvim --headless -u tests/minimal_init.lua -l tests/run.lua

# 真实 Claude 用户级安装 hook E2E（需要 claude/tmux 与可用的 ANTHROPIC_BASE_URL/API_KEY；
# 使用隔离 CLAUDE_CONFIG_DIR 与临时目录；--skip-real 仅跑 CLI 契约）
python3 tests/e2e/claude_install.py

# 提取原版 v1 Hub 并构建 Go
git show HEAD:lua/s2t/output/claude_receiver_hub.py > /tmp/s2t-orig-hub.py
(cd receiver && go build -o /tmp/s2t-go-hub .)

# 本轮实际运行（每配置 0/1/10 会话，预热 5s，采样 30s，每动作 100 次）
python3 tests/bench/receiver.py --original --hub-script /tmp/s2t-orig-hub.py \
  --sessions 0 1 10 --warmup-s 5 --duration-s 30 --deliveries 100 --out /tmp/original.json
python3 tests/bench/receiver.py --backend python --protocol v2 \
  --sessions 0 1 10 --warmup-s 5 --duration-s 30 --deliveries 100 --out /tmp/python-v2.json
python3 tests/bench/receiver.py --backend go --protocol v2 --go-binary /tmp/s2t-go-hub \
  --sessions 0 1 10 --warmup-s 5 --duration-s 30 --deliveries 100 --out /tmp/go-v2.json

# churn（无主会话，20s）
python3 tests/bench/receiver.py --backend python --protocol v2 --sessions 0 \
  --warmup-s 0 --duration-s 1 --deliveries 0 --churn-s 20 --churn-interval-s 0.4 \
  --churn-settle-s 2 --out /tmp/churn-python.json
python3 tests/bench/receiver.py --backend go --protocol v2 --go-binary /tmp/s2t-go-hub \
  --sessions 0 --warmup-s 0 --duration-s 1 --deliveries 0 --churn-s 20 \
  --churn-interval-s 0.4 --churn-settle-s 2 --out /tmp/churn-go.json

# 完整口径（建议维护者切换默认前后执行）
# 预热 60s、采样 600s、3 轮，并另行用 Lua 控制端进行延迟测量与 1 小时 churn
python3 tests/bench/receiver.py --backend go --protocol v2 --go-binary /tmp/s2t-go-hub \
  --sessions 0 1 10 --warmup-s 60 --duration-s 600 --deliveries 100 --rounds 3
```

## 7. 清理

本轮临时目录（bench 临时状态/会话目录、Claude 隔离配置、合成插件渲染、tmux 临时 socket、
`/tmp/s2t-*` 测试产物）均已停止对应进程并清理；隔离真实 Claude 测试未触碰用户既有配置与会话。
脱敏后的测量 JSON 与完整离线测试日志归档于
`docs/acceptance/20261218-receiver-performance/evidence/`；仓库中仅保留实现、测试、文档与证据。
