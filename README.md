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

1. 运行 `:S2TConfig` 打开凭证文件 `stdpath('data')/s2t/credentials.json`（首次运行会自动创建模板并设为 `0600` 权限）。
2. 运行 `:S2TRecord` 开始录音，再次运行 `:S2TRecord` 停止并转写。
3. 在弹窗中确认结果：`Enter` 贴入，`y` 复制，`q` 取消。 With `s2t-memory` enabled, the confirm window lists replacement pairs by default (`gm` review, `r` restore once, `gr` preview hand-edit rules); bare `:S2TMemory` opens the review panel (see `docs/s2t-memory.zh.md`).
4. 运行 `:S2THistory` 查看可搜索的历史列表。
5. 运行 `:S2TPolish` 对选区/当前行/最近转写结果进行 DeepSeek 处理。

## 命令

- `:S2TRecord`：开始/停止录音并转写
- `:S2TTranscribeLast`：重新转写最近一次音频
- `:S2TCancel`：取消录音/转写/DeepSeek 任务
- `:S2THistory`：历史列表（`Enter` 插入，`Ctrl-y` 复制，`Ctrl-r` 重新转写，`Ctrl-d` 删除，`Ctrl-p` DeepSeek）
- `:S2TPolish`：DeepSeek `vibe coding` 工作流，带对比确认
- `:S2TLogs`：查看日志
- `:S2TDebugOn` / `:S2TDebugOff`：调试日志开关（标志文件：`/tmp/speech-to-text-debug.flag`）
- `:S2TTraceOn` / `:S2TTraceOff`：追踪日志开关（标志文件：`/tmp/speech-to-text-trace.flag`）

## cmux targets (disabled by default)

`output.cmux.enabled` defaults to `false`. When disabled or when the current tabpage has no binding, S2T.nvim never invokes the cmux CLI, and local paste, copy, cancel, polish, and all original keymaps remain unchanged.

```lua
require("s2t").setup({
  output = {
    target_scope = "context", -- "context": same cmux workspace or same working directory; "all": no filtering
    cmux = {
      enabled = false,          -- enable target selection/preview inside cmux
      cli = "cmux",
      dispatch_timeout_ms = 5000,
      -- Optional Claude receiver settings (state file defaults to stdpath("data")/s2t/claude-receiver.json):
      -- claude_receiver = {
      --   state_file = "...",
      --   backend = "python",              -- "python" | "go"; Go binary built via scripts/build-receiver-hub.sh
      --   go_binary = "~/.local/share/nvim/s2t/bin/s2t-receiver-hub",
      --   fallback_to_python = true,
      --   auto_start = true,
      --   compatibility = "strict",        -- explicit "legacy" only for old manual v1 hub
      --   timeout_ms = 4400,
      -- },
      -- Optional Pi/OMP extension CLI paths (multi-agent requires backend = "go"):
      -- agent_extensions = { pi_cli = "pi", omp_cli = "omp" },
    },
  },
})
```

Commands available when enabled:

- `:S2TClaudeInstall` / `:S2TClaudeUpdate` / `:S2TClaudeRotate` / `:S2TClaudeUninstall`: explicit one-time user-scope Claude Code plugin install, refresh, credential rotation (restart affected sessions), and uninstall. Installation is never automatic; unrelated plugins/settings and manual `--plugin-dir` copies are preserved.
- `:S2TPiInstall` / `:S2TPiUninstall` / `:S2TOmpInstall` / `:S2TOmpUninstall`: explicitly install or disable/remove the Pi / OMP receiver extension. Requires a Go hub (`output.cmux.claude_receiver.backend = "go"`); install renders a private `0700/0600` copy with only that agent's install secret, and uninstall revokes pending deliveries for that agent without affecting the other clients. Runtime compatibility is gated by the wire protocol version and runtime-declared capabilities; client, plugin-template and extension versions are diagnostic metadata only, so version bumps do not disable existing sessions unless the protocol changes. Opening `:S2TTarget` auto-refreshes owned stale extension/plugin copies (restart the client session to load them) and never auto-installs missing extensions.
- Shell deployment (no Neovim needed): `./scripts/install-receiver-plugins.sh` installs/updates the Claude Code plugin and available Pi/OMP extensions, reuses existing extension secrets, and verifies rendered copies against the current repository templates, `0700/0600` permissions, secret isolation, and the running Go hub. Use `--verify-only` to re-check, `--agents claude,omp` to narrow targets, and `--json` for machine output; rebuild Go changes with `./scripts/build-receiver-hub.sh` first. The script and Neovim commands share the same install directories, `.s2t-install.json` marker, and secret lifecycle.
- `:S2TDoctor`: read-only diagnostics (receiver state, blocking reason, next step, hub instance and registered sessions; never starts a service or prints secrets; visible even when `ui.notify=false`)
- `:S2TTarget`: choose and bind a Claude Code / Pi / OMP terminal target for the current tabpage (shows workspace, terminal name, short id, and receiver readiness; Codex support is dropped, so Codex rows are diagnostic-only and refuse delivery; hidden/unregistered/stale targets keep their row for troubleshooting and are blocked from mis-delivery; bindings are per tabpage and cleaned up when a tab closes). With `output.target_scope = "context"` (default), the selector lists only targets in the current cmux workspace or the same canonical working directory (exact path match); `"all"` restores the unfiltered list. An already bound out-of-scope target stays pinned with a marker, unknown working directories stay visible, and configured SSH targets are never filtered by local directory.
- `:S2TTargetInfo`: show the current tabpage target, visibility, receiver status, blocking reason, and next step
- `:S2TTargetClear`: clear the current tabpage binding and revoke unsubmitted remote authorization for that page

A bound confirmation popup shows target and state in the popup border (never in the text body):

- Normal mode `Enter`: submit the final text once; `Ctrl-S` (normal or insert mode): fill only; insert-mode `Enter` keeps newlines
- Normal mode `Tab`: temporarily switch this request's target without changing the tab's default binding; `f`: re-flash; `y`: copy; `p`: polish; `q` / `Esc`: cancel
- Hidden targets and flash failures are reported explicitly; the plugin never changes cmux focus/workspace, and never falls back to another session or the originating buffer
- While sending, duplicate confirmation and target changes are blocked; explicit failure unlocks and keeps text and target; unknown results ask you to verify the receiver first, forbid automatic retry, and allow re-confirmation after editing
- History replay (`Ctrl-r`) and standalone selection/history polish stay local

**Version limits and receiver status**: topology, target selection, visible flashing, and focus preservation are verified on cmux 0.62.2, Claude Code 2.1.352/2.1.348, Pi 0.73.1, and OMP 19.7.0. **Codex support is dropped**: Codex is not a supported delivery target.

- **Claude Code (2.1.352 user-scope install verified; 2.1.348 live matrix verified)** uses the official in-session plugin function hooks plus a local loopback receiver hub. One-time user-scope install (explicit command, affects all projects; existing Claude sessions need a restart to load the plugin):

  ```vim
  :S2TClaudeInstall
  ```

  Or from shell: `python3 lua/s2t/output/claude_receiver_hub.py install`. After enabling `output.cmux.enabled`, ordinary `claude` launches register automatically; S2T starts one shared per-user hub on demand and stops it when idle/disabled. The protocol v2 hub uses signed HMAC-SHA256 requests without sending long-term secrets, challenge-proof instance verification, same-connection server proof before prompt text is written, long polling with exponential backoff, per-session draft/busy guards, matched receipts, and unknown-result semantics without automatic retry. Backends: optimized Python (default) and optional Go built with `scripts/build-receiver-hub.sh` (`backend = "go"`, same wire protocol, automatic fallback reports reason and recovers Python). State `0600`/dir `0700`, installed copy `0700/0600`; tokens and prompt text are never logged or placed in process arguments.

  Manual `--plugin-dir` compatibility remains available: `claude_receiver_hub.py setup` renders a plugin directory and `serve --state-file …` runs a manual hub; launch `claude --plugin-dir <rendered-plugin-dir>`. Explicit `compatibility="legacy"` is required for old v1 wire auth.
- **Pi 0.73.1 / OMP 19.7.0**: require the Go hub (`backend = "go"` and a trusted Go binary built via `scripts/build-receiver-hub.sh`). Run `:S2TPiInstall` / `:S2TOmpInstall` explicitly; the extension is rendered into the agent's user-scope extension directory (`~/.pi/agent/extensions/s2t-receiver` / `~/.omp/agent/extensions/s2t-receiver`) and auto-discovered on ordinary launches. In-session fill and submit are supported with draft/busy/queue/dialog/attachment guards, readback and correlated receipts; `:S2TDoctor` reports installed extension state and live Hub sessions. If `PI_CODING_AGENT_DIR` is set (both clients honor it), configure distinct `output.cmux.agent_extensions.pi_dir` / `omp_dir`; installation refuses an ambiguous shared directory. Switching back to Python disables multi-agent targets while keeping Claude working.
- **Codex: support dropped.** Codex CLI is explicitly unsupported and will not be delivered to. Isolated TUI + shared app-server experiments show `turn/start` and `thread/queue/add` start a new turn while an existing composer draft remains, `codex queue --message` puts body text in process argv and returns only a queued id without a matched completion receipt, no composer/draft API exists in the schema, and thread identity is not continuously bound to the cmux surface (same-PID thread switch can deliver to a hidden old thread). The adapter stays disabled and send-only mode is not planned. Evidence: `tests/e2e/codex.md`.

See `docs/claude-receiver-protocol.md`, `docs/cmux-compatibility.md`, `docs/acceptance/claude-receiver-performance.md`, `docs/acceptance/multi-agent-receiver.md`, `tests/e2e/codex.md`, `tests/e2e/voice_agents.py`, and the latest live matrix report `docs/acceptance/20261217-011917/report.md`. The offline suite never touches real cmux or cloud services:

```sh
nvim --headless -u tests/minimal_init.lua -l tests/run.lua
```

## Local and SSH targets: tmux and plain SSH terminals (disabled by default)

Enable tmux targets with `output.tmux.enabled = true` (default `false`). The local provider uses `output.tmux.local_enabled` (default `true`) and the user's default tmux server unless `output.tmux.socket` names one. SSH hosts are configured explicitly as trusted aliases; they are never auto-discovered or taken from arbitrary input:

```lua
output = {
  target_scope = "context", -- "context": same cmux workspace or same working directory; "all": no filtering
  cmux = { enabled = false },
  tmux = {
    enabled = true,
    local_enabled = true,
    socket = nil,             -- optional local socket name or absolute path
    dispatch_timeout_ms = 5000,
    hosts = {
      { ssh = "Nuc", alias = "Nuc", socket = nil, dispatch_timeout_ms = 15000 },
    },
  },
}
```

- `:S2TTarget` lists cmux surfaces in the current workspace or same directory, local tmux panes whose working directory matches Neovim's current directory (including other windows and detached sessions), and for every configured SSH host both remote tmux panes and Agents registered from a plain interactive SSH terminal (`source = "ssh"`, `location.type = "ssh_tty"`). Remote tmux rows prefer their tmux location; a plain SSH terminal never downgrades tmux/cmux identity. SSH TTY rows show `<host> · SSH · pts/N · Claude|Pi|OMP · <session short>` so two Agents in the same directory on different terminals stay distinguishable. Directory matching for local targets uses canonicalized exact paths, and `output.target_scope = "all"` disables filtering (configured SSH targets are never filtered by local directory). `:S2TTargetInfo` for SSH targets queries the remote Hub via the remote helper's read-only `status` operation (it never starts the remote Hub and never uses the local Hub's sessions/port) and distinguishes `ok` (connected), `offline` (Hub unreachable), `unregistered`, `identity_stale` (replaced or generation/location changed), `backgrounded` (temporarily not in foreground) and `capability_blocked` (upgrade needed). `:S2TTargetClear` removes the tab binding and revokes unsubmitted authorization.
- Bindings are per tabpage. Confirm windows always display host, terminal location, client and state; `Tab` temporarily switches target for this request only and the next request restores the default binding. Detached/background tmux panes are allowed when the receiver verified their live identity; preview never attaches or steals focus.
- Delivery is receiver-only (no `send-keys`, clipboard or terminal fallback). For tmux locations the hub re-verifies pane TTY, foreground process group, process ancestry and tmux server generation before registration and delivery. For plain SSH `ssh_tty` locations the Go Hub (capability `ssh_tty_v1`, Linux) verifies UID, process start time, controlling terminal device/inode, SSH session-leader ancestry and `sshd` login context via `/proc`, and binds a Hub-issued `location_id`; tmux/cmux processes cannot register as bare TTY, non-SSH local shells cannot register, and a disconnected login, reused PTY inode, replaced process or changed generation invalidates the old binding. Temporarily backgrounded or momentarily unobservable `ssh_tty` processes keep their session record while delivery pauses (`not_foreground` / `identity_unobservable` definite rejection before queuing, no unknown lock); `ssh_tty` targets never fall back to another target. Draft/busy/capability/identity failures are definite rejections with the body preserved. Once body bytes may have been written, timeout, disconnect or receipt mismatch is reported as unknown and locked against automatic retry until the user reviews the receiver and edits the text.
- Local tmux targets use the same local receiver hub as cmux (state and `claude_receiver` settings are shared). SSH targets run a fixed per-user helper over OpenSSH (`BatchMode=yes`, strict host key checking, no PTY, bounded stdio JSON frames, per-destination ControlPath multiplexing); the confirmed body is only written after a correlated ready frame for that connection-bound binding. Python hub supports Claude only and explicitly reports Pi/OMP as unsupported; Pi/OMP require the Go hub with `multi_agent_v1`. Plain SSH `ssh_tty` targets also require the Go hub with `ssh_tty_v1` and an upgraded remote helper (`helper_capabilities` includes `ssh_tty_v1`); older Hubs still list tmux targets and report the upgrade gap explicitly. Plain SSH terminals have no general screen preview: `preview` and the confirm border show metadata-only status (`metadata_only`) without flashing tmux or reporting a fake `visible=false`/offline state. Claude tmux location reporting requires Claude Code 2.1.348+ function hooks (2.1.353 verified locally).
- Remote maintenance (explicit per configured host, optional host argument or picker):
  - `:S2TRemoteInstall [host]` builds a package for the host's OS/arch (Go hub cross-built from the local toolchain), streams it over SSH stdio into a private temp directory, verifies the manifest/checksums, stages, switches, checks binary/template health, and rolls back to the previous install on failure.
  - `:S2TRemoteUpdate [host]` performs the same verified update while preserving receiver credentials and `agent_secrets`; `:S2TRemoteDoctor [host]` is read-only and reports system/arch/Python/tmux, Hub, plugin capabilities and restart requirements; `:S2TRemoteUninstall [host]` revokes/shuts down only the owned managed hub when no other client needs it, removes only owned files and keeps state/credentials.
  - Any package integrity failure, incompatible architecture or non-owned target directory leaves the existing installation untouched.
- `tests/e2e/tmux_voice.py --mode replay --action fill|submit --session-id <id> [--tmux-socket <name> | --ssh-host <alias>] --audio-file <wav>` drives real Neovim recording/ASR/confirm/receipt and verifies transcript user-message deltas; `--mode live` uses the real microphone for the fixed `hello` utterance. `tests/e2e/voice_agents.py` retains its numeric-code regression and adds `--hello` for the fixed utterance.

## Polish diagnostics and search status (`s2t-agent`)

- The `s2t-agent` provider may optionally return `diagnostics`, `tool_counts`, `degrade_codes` and `prompt_version`. The plugin validates them before display/storage: only known enum values/codes and non-negative integers are kept, and unknown fields are dropped. Missing fields, legacy agents, other providers and old history records remain “unknown”; the plugin never infers search or adoption from polished text.
- Search authorization is opt-in (`agent.search = false` by default). The status distinguishes not authorized, not triggered, blocked (not executed), attempted but insufficient/not verified, verified but not adopted, output rejected, and adopted. `search_requests` counts actual search-executor invocations; `candidates` / `verified` / `adopted` are counted per term occurrence independently. Progress stage `searching` only updates the status label to `Searching…` and does not reset the total timeout; queue waiting time is deducted from `timeout_ms`.
- Compare window: press `d` to toggle a read-only diagnostics popup next to the result. It is a separate non-focusable buffer and never modifies the result body or steals focus; existing keys (`Enter`/`Ctrl-s` accept, `y` copy, `q` cancel, `?` key hints) are unchanged. Copy and accept use only the body text, so diagnostics never enter the clipboard, delivered text or history body.
- Diagnostics history metadata is written only when a polish is accepted (local accept or remote-return confirmation), based on the Agent draft at that moment; user edits made afterwards are not recalculated. Cancel and copy do not add history. The fzf history list shows a short summary and its preview shows the read-only details; inserting/copying from history includes only the body.
- Progress and results are accepted only for the matching active request/revision/target; superseded, stale, mismatched or late-cancel responses are ignored. Mixed versions work: an old plugin with a new agent ignores the extra fields, a new plugin with an old agent displays unknown diagnostics, and both-old behavior is unchanged. Rollback keeps the original confirm/copy/cancel flow.

## 环境变量（可选）

- `S2T_DOUBAO_API_KEY`（新版 REST API）
- `S2T_DOUBAO_APP_KEY` / `S2T_DOUBAO_ACCESS_KEY`（兼容旧版 WebSocket）
- `S2T_DOUBAO_SECRET_KEY`（当前未使用；保留以对齐 speech2text 配置）
- `S2T_DEEPSEEK_API_KEY` / `S2T_DEEPSEEK_BASE_URL` / `S2T_DEEPSEEK_MODEL`

## credentials.json 格式

模板文件位于仓库：`credentials.example.json`（请勿提交真实密钥）。

```json
{
  "doubao": { "apiKey": "..." },
  "deepseek": { "apiKey": "...", "model": "deepseek-v4-pro", "baseUrl": "https://api.deepseek.com" }
}
```

## 文档

- 英文索引：`docs/README.md`
- 中文索引：`docs/README.zh.md`
- Vim 帮助：`doc/s2t.txt`（英文标签）、`docs/help.md`（英文指南）、`docs/help.zh.md`（中文指南）

## 故障排除

- 运行 `:checkhealth s2t`
- macOS 麦克风问题：在系统设置中为 Terminal/iTerm/Neovim 授予麦克风权限
- 日志文件：`stdpath('data')/s2t/logs/s2t.log`
  - 为更清晰的调试，每个会话首次写入时会覆盖文件
