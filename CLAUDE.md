# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 强制规则

- **未经用户明确允许，绝对禁止创建新分支**（包括 `git checkout -b`、`git switch -c`、`git worktree` 创建新分支等任何形式）。默认只在当前分支上工作；`main` 上可以直接提交。需要分支时先询问用户并获得明确同意。
- **接收端插件改动后必须脚本部署并校验**：凡修改 `lua/s2t/output/claude_plugin/**`、`receiver/extensions/**`、Claude receiver hub 安装逻辑或 `scripts/install-receiver-plugins.*`，测试通过后必须运行 `./scripts/install-receiver-plugins.sh`，完成本机 Claude Code 插件与 Pi/OMP 扩展的安装/更新以及模板一致性、权限、密钥隔离和 Hub 校验（可再用 `--verify-only` 复核）。不要在交付时要求用户进入 Neovim 手动执行 `:S2TClaudeUpdate` / `:S2TPiInstall` / `:S2TOmpInstall`。若修改了 `receiver/*.go` 或 Go Hub，先运行 `./scripts/build-receiver-hub.sh`。
- **脚本与 Neovim 安装命令必须保持同一套安装约定**：两者共用安装目录、`.s2t-install.json` 所有权标记和密钥策略；更新时必须复用已有 Pi/OMP agent secret（`setup-agent --ensure`），拒绝覆盖非自有目录，Claude 插件刷新不得丢弃 `agent_secrets`，避免重复安装、凭据无故轮换或两边冲突。
- **功能变化必须同步适配 Skill**：凡修改 S2T 的功能性契约或行为（如命令、配置项与配置合并语义、目标绑定与投递流程、SSH/tmux/cmux 路由与协议、接收端或 Hub 接口与生命周期等），必须同步检查并适配 `skills/` 下相关 Skill（`SKILL.md`、`references/`、`scripts/` 中的字段名、流程与假设），不能只改功能而留下过期 Skill。改动 Skill 后须通过测试（`PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s skills/tests`），再执行 `./skills/install.sh` 安装更新本机 Skill，并用 `./skills/install.sh --verify-only` 复核。若核对后确认现有 Skill 不受影响，须在交付说明中写明“已核对 Skill，无需适配”及理由。

## Project Overview

S2T.nvim is a Neovim plugin for speech-to-text transcription and text polishing. It integrates SoX audio recording, Doubao ASR (via Python bridge), and optional DeepSeek text processing with a modern Neovim UI.

## High-Level Architecture

```
┌─────────────────────────────────────────────────────────────┐
│                        UI Layer                             │
│  fzf-lua: History/Logs/Targets                              │
│  nui.nvim: Recording/Progress/Compare/Confirm/Status        │
│  nvim-notify: Notifications (optional)                      │
└─────────────────────────────────────────────────────────────┘
                              ↓
┌─────────────────────────────────────────────────────────────┐
│                    Orchestrator (Lua)                       │
│  lua/s2t/core/orchestrator.lua                              │
│  - Records → Transcribes → Polishes workflow                │
│  - State management (recording/transcribing/polishing)      │
│  - Task cancellation                                        │
└─────────────────────────────────────────────────────────────┘
                              ↓
┌─────────────────────────────────────────────────────────────┐
│                    Business Logic (Lua)                     │
│  audio/recorder.lua     - SoX recording                     │
│  ai/doubao.lua          - ASR service adapter               │
│  ai/deepseek.lua        - Text processing                   │
│  ai/provider.lua        - Providers available for polishing  │
│  store/history.lua      - History persistence               │
│  text/terms.lua         - Programming term correction       │
│  text/sanitize.lua      - Text cleaning                     │
│  output/dispatch.lua    - Output routing (local vs cmux)     │
│  output/claude.lua      - Claude Code receiver adapter      │
│  output/cmux.lua        - cmux tree/flash CLI adapter        │
└─────────────────────────────────────────────────────────────┘
                              ↓
┌─────────────────────────────────────────────────────────────┐
│              Bridge / Receiver Layer                        │
│  lua/s2t/bridge/doubao_bridge.py                            │
│  - Python WebSocket client for Doubao ASR                   │
│  - Binary protocol with GZIP compression                    │
│  lua/s2t/output/claude_receiver_hub.py (+ optional Go)      │
│  - Loopback receiver hub for Claude Code (protocol v2)      │
└─────────────────────────────────────────────────────────────┘
```

## Key Files and Directories

- **plugin/s2t.lua** - Plugin entry point, calls `s2t.bootstrap()`
- **lua/s2t/init.lua** - Bootstrap and setup functions
- **lua/s2t/commands.lua** - All `:S2T*` command definitions
- **lua/s2t/core/orchestrator.lua** - Main workflow coordinator (recording→transcribing→polishing)
- **lua/s2t/core/target.lua** - Per-tabpage cmux target binding and validation
- **lua/s2t/core/doctor.lua** - Read-only receiver/cmux diagnostics (`:S2TDoctor`)
- **lua/s2t/core/claude_install.lua** - User-scope Claude receiver plugin install/update/rotate/uninstall
- **lua/s2t/output/** - Output dispatch, cmux/Claude/Pi/OMP adapters, receiver manager and Python hub (Codex support dropped; diagnostics/refusal only)
- **lua/s2t/output/claude_plugin/** - Claude Code function-hook receiver plugin (hooks.json + receiver.js)
- **receiver/** - Optional Go backend for the receiver hub (`hub.go`, `main.go`)
- **tests/** - Offline test suite (`nvim --headless -u tests/minimal_init.lua -l tests/run.lua`)
- **skills/** - Agent skill sources (`s2t-remote-target`) with standalone installer (`skills/install.py` / `install.sh`); tests via `python3 -m unittest discover -s skills/tests`
- **lua/s2t/config.lua** - Configuration management (loads defaults, merges file/env)
- **lua/s2t/health.lua** - Health check implementation (`:checkhealth s2t`)
- **lua/s2t/bridge/doubao_bridge.py** - Python WebSocket bridge for Doubao ASR
- **doc/s2t.txt** - Vim help documentation

## Common Commands

### Recording & Transcription
- `:S2TRecord` - Start/stop recording (toggles state, triggers transcription on stop)
- `:S2TTranscribeLast` - Re-transcribe the last audio file
- `:S2TCancel` - Cancel ongoing recording/transcribing/polishing

### Text Processing
- `:S2TPolish` - DeepSeek vibe coding (selection/line/last result, paste confirmation)

### History & Management
- `:S2THistory` - Browse/search transcription history (fzf-lua)
  - Enter: insert at cursor
  - Ctrl-y: copy to clipboard
  - Ctrl-p: polish text
  - Ctrl-r: re-transcribe
  - Ctrl-d: delete entry
- `:S2TLogs` - View application logs (fzf-lua)
- `:S2TConfig` - Open `credentials.json` for editing (creates template with 0600 on first use)
- Note: there is no `:S2TDictionary` command; term correction is built into `text/terms.lua`

### cmux Target Routing (disabled by default, `output.cmux.enabled = false`)
- `:S2TTarget` - Bind a Claude Code / Pi / OMP cmux, tmux or SSH target (remote tmux and plain SSH `ssh_tty`) for the current tabpage (fzf-lua)
- `:S2TTargetInfo` - Show current tabpage target, visibility/preview mode and receiver status (SSH queries remote Hub read-only)
- `:S2TTargetClear` - Clear binding and revoke unsubmitted remote authorization
- `:S2TDoctor` - Read-only diagnostics (receiver state, blocking reason, hub instance, sessions)
- `:S2TClaudeInstall` / `:S2TClaudeUpdate` / `:S2TClaudeRotate` / `:S2TClaudeUninstall` - Manage user-scope Claude receiver plugin
- Confirm popup in target mode: `Tab` temporarily switches target, `f` re-flashes, `Enter` submits once, `Ctrl-S` fills only, insert-mode `Enter` inserts newline, `p` polishes, `y` copies, `q`/`Esc` cancels
- Codex support is dropped; the adapter stays disabled for diagnostics/refusal only (no in-session composer draft/fill/submit API)

### Debugging
- `:S2TDebugOn` / `:S2TDebugOff` - Enable/disable debug logging (`/tmp/speech-to-text-debug.flag`)
- `:S2TTraceOn` / `:S2TTraceOff` - Enable/disable trace logging (more verbose, `/tmp/speech-to-text-trace.flag`)

## Configuration

### Configuration File
- Location: `stdpath('data')/s2t/config.json` (permissions: 0600)
- Structure: Versioned config with deep merge of defaults + file + environment

### Environment Variables
- `S2T_DOUBAO_API_KEY` - Doubao API key (REST)
- `S2T_DOUBAO_APP_KEY` / `S2T_DOUBAO_ACCESS_KEY` - Doubao credentials (legacy)
- `S2T_DEEPSEEK_API_KEY` - DeepSeek API key
- `S2T_DEEPSEEK_BASE_URL` - DeepSeek API base URL (default: https://api.deepseek.com)
- `S2T_DEEPSEEK_MODEL` - DeepSeek model (default: deepseek-v4-pro)

### Key Configuration Options
```lua
{
  audio = {
    sox = "sox",              -- SoX executable
    sample_rate = 16000,      -- Recording sample rate
    channels = 1,             -- Mono recording
    save_audio_files = true,  -- Preserve audio files
    record_command = nil,     -- Custom recording command
  },
  doubao = {
    app_key = nil,           -- Doubao app key
    access_key = nil,        -- Doubao access key
    language = "auto",       -- Recognition language
  },
  deepseek = {
    enabled = true,
    api_key = nil,           -- DeepSeek API key
    model = "deepseek-v4-pro",
    temperature = 0.7,
  },
  ai = { provider = nil },   -- nil -> deepseek 默认；"agent" 选择 s2t-agent CLI
  agent = {
    enabled = false,         -- 可选 s2t-agent JSONL provider（`s2t-agent run`）
    bin = "s2t-agent",
    model = nil,             -- 不使用 deepseek.model；nil -> S2T_AGENT_MODEL -> deepseek-flash
    timeout_ms = 10000, max_parallel = 2, queue_limit = 4,
    search = false,          -- context.model_context/memory_terms_model/kinds 默认全关
  },
  output = {
    insert = true,           -- Insert at cursor
    replace_selection = false, -- Replace visual selection
    yank = false,            -- Copy to register
  }
}
```

## Data Storage

### File Structure
```
stdpath("data")/s2t/
├── config.json              -- Non-secret configuration
├── credentials.json         -- API keys (0600)
├── history.json             -- Transcription history
├── claude-receiver.json     -- Claude receiver hub state (0600)
├── logs/
│   └── s2t.log             -- Application logs
└── audio/                   -- Saved audio files (if enabled)
```

### History Record Structure
```json
{
  "id": "uuid",
  "timestamp": "2024-01-15T14:30:22Z",
  "text": "Original transcribed text",
  "provider": "doubao",
  "task_type": "原始/润色/改写/...",
  "duration": 15.3,
  "audio_path": "/path/to/file.wav",
  "metadata": { ... }
}
```

## Dependencies

### Required System Dependencies
- **sox** - Audio recording (16kHz/16bit/mono WAV)
- **python3** - WebSocket bridge for Doubao
- **curl** - HTTP requests to DeepSeek API

### Required Neovim Plugins
- **ibhagwan/fzf-lua** - Fuzzy finder for history/logs/targets
- **MunifTanjim/nui.nvim** - Floating UI components

### Optional Neovim Plugins
- **rcarriga/nvim-notify** - Enhanced notifications

### Dependency Checking
Run `:checkhealth s2t` to verify all dependencies are installed and configured correctly.

## Development Workflow

### Bridge Pattern for ASR
The Doubao ASR uses a **Python bridge** (`lua/s2t/bridge/doubao_bridge.py`) because:
- WebSocket protocol with binary frames + GZIP compression is complex in pure Lua
- Python has mature WebSocket/SSL libraries
- Lua orchestrates the workflow, Python handles protocol details

**Protocol Flow:**
1. Lua spawns Python bridge with audio file path
2. Python connects to `wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async`
3. Python sends JSON config frame + binary audio frames
4. Python receives partial/final results via WebSocket
5. Python emits JSON lines to stdout (status/partial/final/error)
6. Lua parses JSON and updates UI

### UI Architecture
- **fzf-lua** for list-based interactions (searchable, preview, actions)
- **nui.nvim** for floating windows (recording status, progress, comparison)
- **vim.notify** fallback if nui not available
- **nvim-notify** fallback if installed

### Orchestrator State Management
The orchestrator (`lua/s2t/core/orchestrator.lua`) maintains state:
- `recording` - Active recording session
- `transcribe_job` - Active transcription job
- `deepseek_job` - Active DeepSeek processing
- Timers for UI updates (recording duration, etc.)
- Cancellation support (SIGTERM to bridge/job)

### Health Check Implementation
See `lua/s2t/health.lua` for `:checkhealth s2t` implementation. Checks:
- Neovim version (0.10+ recommended)
- System dependencies (curl, sox, python3)
- Plugin dependencies (fzf-lua, nui.nvim)
- API credentials configuration

## Key Implementation Details

### Recording Workflow
1. `:S2TRecord` → `orchestrator.toggle_record()`
2. If not recording → start SoX, show recording UI, start timer
3. If recording → stop SoX, wait for file stable, start transcription
4. Transcription → spawn Python bridge with audio path
5. Bridge emits status/partial/final via JSON lines
6. Final result → insert/replace/yank per config, save to history

### Polishing Workflow
1. `:S2TPolish` → detect source (visual selection / current line / last transcription, in that order)
2. Task is fixed to `vibe coding`; provider is chosen via `ai/provider.lua` (DeepSeek default, or optional `agent` provider from `s2t-agent` when enabled and selected via `ai.provider` / `set_default_provider`)
3. Call DeepSeek API with retry strategy
4. Show confirm/compare window (original vs result)
5. User accepts → apply to buffer / confirmation target, save to history

### Configuration Loading Priority
1. Defaults (`lua/s2t/config/defaults.lua`)
2. Config file (`stdpath('data')/s2t/config.json`)
3. Environment variables (S2T_* prefixes)
4. Runtime setup() call

### Error Handling
- macOS microphone permission check (System Settings → Privacy & Security → Microphone)
- Network timeout handling
- Cancellation support (`:S2TCancel`)
- Debug flag (`/tmp/speech-to-text-debug.flag`) enables detailed logging

## Troubleshooting

### Recording Issues
- **macOS**: Check microphone permissions for Terminal/iTerm/Neovim
- **Linux**: Check sox device availability (`sox -n` test)
- Verify `audio.record_command` if using custom recorder

### Transcription Issues
- Check Doubao credentials (run `:S2TConfig`)
- Verify Python bridge path (`bridge.script` in config)
- Enable debug mode (`:S2TDebugOn`) and check logs

### DeepSeek Issues
- Check DeepSeek API key (`S2T_DEEPSEEK_API_KEY`)
- Verify base URL (default: `https://api.deepseek.com`)
- Check model name (`deepseek-v4-pro`)

### Log Location
- Application logs: `stdpath('data')/s2t/logs/s2t.log`
- Debug mode flag: `/tmp/speech-to-text-debug.flag`

## Vim Documentation

Full documentation available via `:help s2t` after plugin is loaded. Source file: `doc/s2t.txt`

## Development

### No Build Required
This is a Neovim plugin with no build step. Lua files are loaded directly.

### Python Bridge Testing
Test the bridge directly:
```bash
# Check syntax
python3 -m py_compile lua/s2t/bridge/doubao_bridge.py

# Show help (requires valid credentials for full test)
python3 lua/s2t/bridge/doubao_bridge.py --help
```

### Plugin Development
1. **Validate setup**: Run `:checkhealth s2t` inside Neovim
2. **Debug logging**: Enable with `:S2TDebugOn`, check logs with `:S2TLogs`
3. **Trace logging**: More verbose with `:S2TTraceOn`

### Key Architecture Notes
- **Per-tab sessions**: Each tabpage maintains independent recording/transcribing state (`sessions[tabpage]`)
- **Origin tracking**: The `origin` object captures window/tabpage/cursor position before async ops, ensuring UI opens in the correct context
- **Graceful cancellation**: Jobs respond to SIGTERM, state flags (`transcribe_cancelled`, `deepseek_cancelled`) prevent error messages on user cancel

## References

- **README.md** - Installation and quick start guide
- **docs/README.md** / **docs/README.zh.md** - Documentation index
- **docs/ARCHITECTURE.md** / **docs/ARCHITECTURE.zh.md** - Detailed architecture
- **docs/claude-receiver-protocol.md**, **docs/cmux-compatibility.md** - cmux/Claude receiver details
- **doc/s2t.txt**, **docs/help.md**, **docs/help.zh.md** - Vim help and guides
