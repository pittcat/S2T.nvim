# S2T.nvim

[English](README.md) | [中文](README.zh.md)

Neovim 内一键录音（SoX）→ 豆包 ASR 转写（Python bridge）→（可选）DeepSeek（vibe coding）处理，并提供历史/日志（fzf-lua）与浮窗交互（nui.nvim）。

## 依赖

- 必需：`sox`、`python3`、`curl`
- 推荐插件依赖：
  - `ibhagwan/fzf-lua`（历史/日志 UI）
  - `MunifTanjim/nui.nvim`（录音/进度/对比浮窗）
  - `rcarriga/nvim-notify`（可选通知增强）

## 安装（lazy.nvim）

```lua
{
  "pittcat/S2T.nvim",
  dependencies = {
    "ibhagwan/fzf-lua",
    "MunifTanjim/nui.nvim",
    "rcarriga/nvim-notify",
  },
  config = function()
    require("s2t").setup({
      -- 可选覆盖配置
    })
  end,
}
```

## 快速开始

1. `:S2TConfig` 打开凭证文件 `stdpath('data')/s2t/credentials.json`（首次会写入模板并设为 `0600`）
2. `:S2TRecord` 开始录音，再执行一次 `:S2TRecord` 停止并转写
3. 转写确认窗口：`Enter` 贴入，`y` 复制，`q` 取消；启用 `s2t-memory` 时列表默认展开每处替换对照，`gm` 核对、`r` 仅本次恢复、`gr` 预览手改规则；无参 `:S2TMemory` 打开审核面板（详见 `docs/s2t-memory.zh.md`）
4. `:S2THistory` 打开历史列表（fzf-lua）
5. `:S2TPolish` 对选区/当前行/最近转写做润色（默认 DeepSeek，可配 `s2t-agent`）并对比确认

## 命令

- `:S2TRecord`：开始/停止录音并转写
- `:S2TTranscribeLast`：重新转写最近一次音频
- `:S2TCancel`：取消录音/转写/DeepSeek 任务
- `:S2THistory`：历史列表（Enter 插入，`ctrl-y` 复制，`ctrl-r` 重新转写，`ctrl-d` 删除，`ctrl-p` DeepSeek 处理）
- `:S2TPolish`：AI 润色（默认 DeepSeek，可选 `s2t-agent`；固定 `vibe coding`，对比窗口确认后再贴入）
- `:S2TLogs`：查看日志
- `:S2TDebugOn` / `:S2TDebugOff`：调试日志开关（flag：`/tmp/speech-to-text-debug.flag`）
- `:S2TTraceOn` / `:S2TTraceOff`：Trace 日志开关（flag：`/tmp/speech-to-text-trace.flag`，更详细）

## cmux 目标（默认关闭）

`output.cmux.enabled` 默认为 `false`。关闭或当前 Tabpage 没有绑定时，插件不调用 cmux CLI，本地粘贴、复制、取消、润色和原快捷键保持不变。

```lua
require("s2t").setup({
  output = {
    cmux = {
      enabled = false,          -- 设为 true 后在 cmux 终端内启用目标选择/预览
      cli = "cmux",
      dispatch_timeout_ms = 5000,
      -- 可选 Claude 接收端配置（状态文件默认 stdpath("data")/s2t/claude-receiver.json）：
      -- claude_receiver = {
      --   state_file = "...",
      --   backend = "python",              -- "python" | "go"；Go 二进制用 scripts/build-receiver-hub.sh 构建
      --   go_binary = "~/.local/share/nvim/s2t/bin/s2t-receiver-hub",
      --   fallback_to_python = true,
      --   auto_start = true,
      --   compatibility = "strict",        -- 仅旧版手动 v1 Hub 才显式设置 "legacy"
      --   timeout_ms = 4400,
      -- },
      -- Pi/OMP 接收扩展 CLI 路径（多端能力要求 backend = "go"）：
      -- agent_extensions = { pi_cli = "pi", omp_cli = "omp" },
    },
  },
})
```

开启后可用的命令：

- `:S2TClaudeInstall` / `:S2TClaudeUpdate` / `:S2TClaudeRotate` / `:S2TClaudeUninstall`：显式一次性用户级 Claude Code 插件安装、刷新、轮换凭据（提示重启受影响会话）与卸载。安装不会自动触发；保留无关插件/设置与手动 `--plugin-dir` 副本。
- `:S2TPiInstall` / `:S2TPiUninstall` / `:S2TOmpInstall` / `:S2TOmpUninstall`：显式安装或停用/移除 Pi / OMP 接收扩展。需要 Go Hub（`output.cmux.claude_receiver.backend = "go"`）；安装副本权限为目录 `0700`/文件 `0600`，只含该 agent 的安装密钥；卸载会立即撤销该 agent 未发出的投递，且不影响另一端。兼容性由协议、扩展模板版本与运行时能力探测共同校验，客户端版本仅作诊断。打开 `:S2TTarget` 会自动刷新自有的过期扩展/插件副本（需重启客户端会话加载），不会自动安装缺失扩展。
- 脚本部署（无需进入 Neovim）：`./scripts/install-receiver-plugins.sh` 安装/更新 Claude Code 插件与可用的 Pi/OMP 扩展，复用已有扩展密钥，并校验渲染副本与仓库模板一致、`0700/0600` 权限、密钥隔离及运行中的 Go Hub；`--verify-only` 仅校验、`--agents claude,omp` 限定目标、`--json` 输出机器可读结果。Go 代码有改动时先执行 `./scripts/build-receiver-hub.sh`。脚本与 Neovim 命令共用安装目录、`.s2t-install.json` 标记与密钥生命周期。
- `:S2TDoctor`：只读诊断（接收状态、阻断原因、下一步、Hub 实例与已登记会话；不启动服务、不输出密钥；`ui.notify=false` 时也可见）
- `:S2TTarget`：在当前 Tabpage 选择并绑定 Claude Code / Pi / OMP 终端目标（显示工作区、终端名、短标识与接收就绪状态；Codex 支持已放弃，Codex 行仅供诊断并拒绝投递；隐藏/未注册/身份失效行保留供排错并阻止误发；每个 Tabpage 独立绑定，关页自动清理）
- `:S2TTargetInfo`：查看当前 Tabpage 的目标、可见性、接收状态、阻断原因与下一步
- `:S2TTargetClear`：清除当前 Tabpage 绑定，同时撤销该页尚未提交的远端授权

带目标的确认浮窗会把目标和状态显示在浮窗边框（不进入正文）：

- 普通模式 `Enter`：提交最终文本一次；`Ctrl-S`（普通或插入模式）：只填入；插入模式 `Enter` 保留换行
- 普通模式 `Tab`：临时切换本次请求目标（不改变该页默认绑定）；`f`：重闪目标；`y`：复制；`p`：润色；`q` / `Esc`：取消
- 隐藏目标或闪烁失败会在边框与通知中明确提示，全程不主动切换焦点或工作区；不会自动重投当前焦点或其他会话
- 发送中屏蔽重复确认并禁用改投；明确拒绝/失败会解锁并保留正文与目标；结果未知时提示先核对接收端，禁止自动重试，修改正文后可重新确认
- 历史回放（`Ctrl-r`）与独立的选区/历史润色保持本地行为

**版本限制与接收端状态**：已在 cmux 0.62.2、Claude Code 2.1.352/2.1.348、Pi 0.73.1、OMP 19.7.0 上验证。**Codex 支持已放弃**：Codex 不是受支持的投递目标。

- **Claude Code（2.1.352 用户级安装实测；2.1.348 真机矩阵已验证）** 通过官方会话内插件 function hooks + 本机 loopback 接收端 hub 支持。一次性用户级安装由显式命令触发（对所有项目生效；已有 Claude 会话需重启加载插件）：

  ```vim
  :S2TClaudeInstall
  ```

  或命令行 `python3 lua/s2t/output/claude_receiver_hub.py install`。启用 `output.cmux.enabled` 后，普通 `claude` 启动即自动注册；S2T 按需拉起同一用户共享的单个 Hub，关闭/禁用时不拉起服务。协议 v2 使用不传长期密钥的 HMAC-SHA256 请求签名、挑战证明实例身份、写入正文前的同连接服务端证明、长轮询与指数退避、逐会话草稿/忙碌保护、匹配回执与未知结果禁止自动重试。后端支持优化 Python（默认）和可选 Go（`scripts/build-receiver-hub.sh`，`backend="go"`，同协议，失败时报告原因并恢复经验证 Python）。状态文件 `0600`/目录 `0700`，安装副本 `0700/0600`；凭据与正文不进入日志或进程参数。

  仍保留手动 `--plugin-dir` 兼容：`claude_receiver_hub.py setup` 渲染插件目录，`serve --state-file …` 手动启动 Hub，随后 `claude --plugin-dir <rendered-plugin-dir>`。旧版 v1 线协议需显式设置 `compatibility="legacy"`。
- **Pi 0.73.1 / OMP 19.7.0**：需要 Go Hub（`backend = "go"`，Go 二进制通过 `scripts/build-receiver-hub.sh` 构建并置于可信路径）。显式执行 `:S2TPiInstall` / `:S2TOmpInstall` 将扩展渲染到该客户端用户级扩展目录（`~/.pi/agent/extensions/s2t-receiver` / `~/.omp/agent/extensions/s2t-receiver`），普通启动即自动发现。真实会话内支持填入与提交，具备草稿/忙碌/排队/弹窗/附件保护、回读校验与匹配回执；`:S2TDoctor` 显示扩展安装状态与在线 Hub 会话。若设置了 `PI_CODING_AGENT_DIR`（两端都遵循该变量），请显式配置不同的 `output.cmux.agent_extensions.pi_dir` / `omp_dir`，否则安装在共享目录时会拒绝。回退 Python 后多端目标停用，Claude 旧路径继续工作。
- **Codex：支持已放弃。** Codex CLI 明确不受支持，不会向它投递。隔离真实 TUI + 共享 app-server 实验显示 `turn/start` 与 `thread/queue/add` 在已有 composer 草稿时仍开启新轮次；`codex queue --message` 正文进入进程参数且只返回排队 id、无匹配完成回执；schema 无 composer/草稿接口，线程身份也未持续绑定到 cmux surface（同 PID 切换线程可向隐藏旧线程投递）。Codex 适配器保持禁用，也不计划提供仅发送模式。证据见 `tests/e2e/codex.md`。

详见 `docs/claude-receiver-protocol.md`、`docs/cmux-compatibility.md`、`docs/acceptance/claude-receiver-performance.md`、`docs/acceptance/multi-agent-receiver.md`、`tests/e2e/codex.md`、`tests/e2e/voice_agents.py` 与真机矩阵报告 `docs/acceptance/20261217-011917/report.md`。离线测试不访问真实 cmux 或云端：

```sh
nvim --headless -u tests/minimal_init.lua -l tests/run.lua
```

## 本机与 SSH 目标（tmux 与普通 SSH 终端，默认关闭）

设置 `output.tmux.enabled = true` 启用 tmux 目标（默认 `false`）。本机提供方由 `output.tmux.local_enabled` 控制（默认 `true`），默认使用用户默认 tmux server，也可用 `output.tmux.socket` 指定命名 socket 或绝对路径。SSH 主机必须显式配置为受信别名，不会自动扫描 SSH 配置：

```lua
output = {
  cmux = { enabled = false },
  tmux = {
    enabled = true,
    local_enabled = true,
    socket = nil,             -- 可选：本机 socket 名或绝对路径
    dispatch_timeout_ms = 5000,
    hosts = {
      { ssh = "Nuc", alias = "Nuc", socket = nil, dispatch_timeout_ms = 15000 },
    },
  },
}
```

- `:S2TTarget` 并列列出 cmux、本机 tmux 全部窗口/窗格（含非当前窗口与 detached 会话），以及已配置 SSH 主机上的两类目标：远端 tmux 窗格与普通交互式 SSH 终端中已注册的 Claude/Pi/OMP（`source = "ssh"`、`location.type = "ssh_tty"`）。普通 SSH 终端行显示 `<主机> · SSH · pts/N · Claude|Pi|OMP · <会话短标识>`，同目录多终端可区分；显式 tmux/cmux 身份优先，不会降级成裸 TTY。确认窗始终显示主机、终端位置、客户端与状态；`Tab` 仅临时改投本次请求，下一次恢复默认绑定；`f` 对 tmux 在可见窗格给定位提示，对普通 SSH 终端只刷新元数据（无屏幕预览，也不显示伪造的后台/离线），不 attach 也不抢焦点。`Clear`/关页会撤销未提交授权。`:S2TTargetInfo` 对 SSH 目标只走远端 helper 的只读 `status` 查询（不会启动远端 Hub，也不会用本机 Hub 分类或显示本机端口），明确区分已连接、离线、未注册、身份过期、暂时在后台和版本/能力不支持。
- 投递只走 Receiver（禁止 `send-keys`、剪贴板或终端兜底），支持 Ctrl-S 只填入与普通模式 Enter 提交一次。tmux 目标由 Hub 在注册和发放正文前重查 pane TTY、前台进程组、进程祖先和 tmux server 启动代次；Shell 接管、客户端替换或 server 重建都会使旧目标失效。普通 SSH `ssh_tty` 目标由 Linux Go Hub（`ssh_tty_v1`）通过 `/proc` 核验 UID、进程启动时间、控制终端设备/inode、登录会话与 `sshd` 祖先关系并签发 `location_id`，要求绑定代次精确匹配；断开重登复用同一 TTY 号、进程或终端替换后旧绑定拒绝投递。暂时退到后台或短暂无法核实时暂停投递（明确拒绝且不置 unknown 锁，身份不被清除），恢复前台后仍只允许同一身份投递。草稿/忙碌/能力不足/身份失效明确拒绝并保留正文；正文可能写出后若超时、断线或回执不匹配，一律按未知处理并锁定自动重试，需先核对接收端再编辑重发。
- 本机 tmux 复用本地接收端 Hub 与状态文件；SSH 通过固定 OpenSSH 命令启动用户级 helper（`BatchMode=yes`、严格主机密钥、无 PTY、有长度上限的标准流 JSON 帧、按目的端隔离的连接复用）。代理先返回与请求关联的目标就绪帧，同一通道复核后才写正文；正文与密钥不进入 argv、日志或诊断。Python Hub 仅支持 Claude，并明确提示不支持 Pi/OMP；Pi/OMP 需 Go Hub 的 `multi_agent_v1`。普通 SSH `ssh_tty` 投递还需支持 `ssh_tty_v1` 的 Go Hub 与升级后的远端 helper；旧 Hub 仍列出 tmux 目标并明确提示升级缺口。Claude 的 tmux 位置上报依赖 Claude Code 2.1.348+ 的 function hooks（本机 2.1.353 已验证）。
- 远端维护命令（可选带主机别名；否则从已配置主机选择）：
  - `:S2TRemoteInstall [host]` 按目标系统/架构构建安装包（Go Hub 交叉编译），经 SSH 标准流传入私有临时目录，校验清单与哈希后暂存、切换、健康检查；失败自动恢复旧版本。
  - `:S2TRemoteUpdate [host]` 执行同样的校验更新并保留接收端凭据与 `agent_secrets`；`:S2TRemoteDoctor [host]` 为只读诊断（系统、架构、Python、tmux、Hub、插件能力、是否需重启）；`:S2TRemoteUninstall [host]` 先撤销/停止仅由本安装管理的 Hub（不破坏其他客户端），只移除自有文件并保留状态文件与凭据。
  - 校验失败、架构不兼容或目标路径非自有目录时，原安装保持不变。
- `tests/e2e/tmux_voice.py` 支持回放（`--mode replay --audio-file` 经真实 Doubao ASR、真实 Neovim 确认窗与匹配回执，并读取会话记录核对独立用户消息增量）与真实麦克风（`--mode live` 说 hello）；`tests/e2e/voice_agents.py` 保留数字口令回归并可用 `--hello` 切换固定口令。

## 环境变量（可选）

- `S2T_DOUBAO_API_KEY`（新版 REST API）
- `S2T_DOUBAO_APP_KEY` / `S2T_DOUBAO_ACCESS_KEY`（旧版 WebSocket 兼容）
- `S2T_DOUBAO_SECRET_KEY`（当前不使用，仅用于与 speech2text 配置对齐）
- `S2T_DEEPSEEK_API_KEY` / `S2T_DEEPSEEK_BASE_URL` / `S2T_DEEPSEEK_MODEL`

## 润色 Provider（`deepseek` / `s2t-agent`）

默认润色 Provider 仍是 `deepseek`（`deepseek-v4-pro`）。可选启用外部 `s2t-agent run`（JSONL 协议 `v:1`）作为 `"agent"` Provider：

```lua
require("s2t").setup({
  ai = { provider = "agent" }, -- "deepseek" | "agent" | nil；nil 时优先 deepseek
  agent = {
    enabled = true,             -- 默认 false
    bin = "s2t-agent",          -- PATH 命令名/绝对路径，或以 .ts/.js 结尾的脚本路径
    bun_bin = "bun",            -- 仅 .ts 脚本时以 bun --no-env-file 启动
    model = nil,                -- 显式 agent 模型；nil -> S2T_AGENT_MODEL -> deepseek-flash
    timeout_ms = 10000,         -- 含排队等待的总超时
    max_parallel = 2,           -- 单 Neovim 实例最多同时运行的 agent 进程数
    queue_limit = 4,            -- 排队队列上限；溢出立即回退原文并提示 busy
    search = false,             -- 公网术语搜索授权，默认关闭
    context = {
      model_context = false,    -- 本地上下文片段是否允许发送给模型，默认 false
      memory_terms_model = false, -- Memory 替换词是否允许发送给模型，默认 false
      kinds = {},               -- 宿主可提供上下文 kind 子集（如 { "session", "document" }）；空表示不提供
    },
  },
})
```

- 选择优先级：运行时 `set_default_provider(...)` > `ai.provider`（可用时）> 首个可用 Provider（`deepseek` 排第一，故默认仍为 `deepseek`）。也可执行 `:lua require('s2t.ai.provider').set_default_provider('agent')` 临时切换。
- 模型优先级：`agent.model` 非空时写入 `start.model` 并传 `S2T_AGENT_MODEL`，否则交给 CLI 的 `S2T_AGENT_MODEL` -> `deepseek-flash`；绝不把 `deepseek.model`（默认 `deepseek-v4-pro`）或 `DEEPSEEK_MODEL` 传给 agent。子进程环境为白名单（PATH/HOME/TMPDIR/LANG 与解析后的 `deepseek.api_key`），不透传豆包密钥或 `S2T_DEEPSEEK_MODEL`，二进制也不读取 `.env`。
- 隐私与快照：Memory 快照在 `memory:on_polish` 与清空建议之前采集，已替换项与建议项均带 `export_model = false`，位置被手改挪动且校验不通过的范围直接丢弃；仅当 `context.kinds` 显式包含 `session`/`document` 时才应答本地 `context_request`（其余 kind 回 `denied`/`unavailable`）。
- 学习与并发：`asr` 学习段只记录确认窗内的人类手改，模型改写只作为下一 `polish_N` 阶段的 `before` 基线，整段采纳模型改写不会产生模型文本的 `asr` 学习样本。同一确认窗口发起新润色会静默取消旧请求，迟到结果按 `request_id`/`revision`/`target_id` 拒收；投递目标中途变化时丢弃模型文本并保留润色前原文；`:S2TCancel` 取消后恢复到可编辑的润色前确认文本；Neovim 退出时自动清理全部 agent 子进程。

## 润色诊断与搜索状态（`s2t-agent`）

- `s2t-agent` 结果可选携带 `diagnostics`、`tool_counts`、`degrade_codes`、`prompt_version`。插件在展示/存储前做白名单校验：只保留已知枚举/降级码和非负整数，丢弃未知字段。字段缺失、旧版 Agent、其他 Provider、旧历史记录一律显示“未知”，插件绝不从润色正文推断搜索或采用状态。
- 搜索授权默认关闭（`agent.search = false`）。状态区分未授权、未触发、受阻（未执行）、已尝试但证据不足/未核验、已核验但未采用、输出被拒、已采用。`search_requests` 统计搜索执行器的实际调用次数；`candidates` / `verified` / `adopted` 按术语出现位置独立计数。进度阶段 `searching` 只把状态文字更新为 `Searching…`，不重置总超时；排队等待时间计入并从 `timeout_ms` 中扣除。
- 对比窗口：按 `d` 打开/关闭只读诊断弹窗；它是独立且不抢焦点的 buffer，不修改润色正文，原有按键（`Enter`/`Ctrl-s` 接受、`y` 复制、`q` 取消、`?` 按键提示）保持不变。复制和接受只使用正文，诊断不会进入剪贴板、投递文本或历史正文。
- 只有接受润色（本地接受或远端返回确认接受）时才把当时 Agent 草稿的精简诊断摘要写入历史 `polish_diagnostics` 元数据；用户之后的编辑不重算统计。取消与复制不新增历史。fzf 历史列表显示摘要、预览显示只读详情，插入/复制历史只包含正文。
- 进度与结果仅接受匹配当前活动请求（`request_id` 及可选 `revision`/`target_id`）；被取代、旧 revision、目标不匹配、取消后的迟到响应一律忽略。混合版本兼容：旧插件配新 Agent 忽略新增字段，新插件配旧 Agent 显示诊断未知，双旧行为不变；回滚后仍保留原有确认/复制/取消流程。

## credentials.json 格式

仓库内提供模板：`credentials.example.json`（请勿提交真实密钥）。

```json
{
  "doubao": { "apiKey": "..." },
  "deepseek": { "apiKey": "...", "model": "deepseek-v4-pro", "baseUrl": "https://api.deepseek.com" }
}
```

## 文档导航

- 英文文档索引：`docs/README.md`
- 中文文档索引：`docs/README.zh.md`
- Vim 帮助：`doc/s2t.txt`（英文标签帮助）、`docs/help.md`（英文说明）、`docs/help.zh.md`（中文说明）

## 排错

- `:checkhealth s2t`
- macOS 录音失败：检查麦克风权限（系统设置 -> 隐私与安全性 -> 麦克风，给 Terminal/iTerm/Neovim 授权）
- 日志：`stdpath('data')/s2t/logs/s2t.log`
  - 日志文件在本次会话首次写入时会覆盖旧内容（便于只看本次流程）
