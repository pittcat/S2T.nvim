---
name: s2t-remote-target
description: Diagnose, configure and end-to-end verify S2T.nvim speech-to-text delivery to a remote Linux/Unix machine running Claude Code (or Pi/OMP) inside remote tmux over SSH. Given an SSH IP or alias (and optional user) plus local Neovim/tmux context, finds why S2TTarget cannot find/connect to remote (hosts empty, tmux_remote false, SSH key/host-key/alias mismatch, wrong user because hosts[].ssh is positional, Wi-Fi vs wired NIC/IP mismatch, missing s2t-remote.py helper or Hub, Claude running outside remote tmux, function-hook plugin disabled or wrong Claude version, startup trust dialog, Hub cold-start / transient unregistered race), configures output.tmux.hosts with minimal blast radius, runs S2TRemoteInstall, starts remote tmux Claude safely, binds the local tab and proves fill/submit receipts with independent remote screen checks. Use for Chinese or English requests such as "S2T 连不到 remote", "语音转写发不到远端", "配置 S2T 远端机器 / SSH IP user", "S2TRemoteInstall / S2TRemoteDoctor", "左 tmux local 右 ssh 发文字", "验收 S2T 远端投递", or "S2T remote target doctor/setup/verify".
---

# s2t-remote-target

One skill, three modes over one shared evidence chain:

| Mode | Trigger intent | Side effects allowed | Result |
| --- | --- | --- | --- |
| `doctor` (排查) | "为什么连不到 remote / 找不到目标 / 定位一下", or only an IP without "配好" | **Strictly read-only** (local files, `ssh -G`, BatchMode read-only probes, Neovim read probes). Never writes config, never installs, never answers trust prompts, never sends tmux keys to existing sessions | Layered evidence, root cause(s), exact fix steps |
| `verify` (校验) | "验收 / 测一下远端能不能收到 / 校验投递" | Only delivery tests (`fill`, and `submit` only if authorized); may bind target if requested | Correlated Hub/dispatch receipts + independent remote pane/screen proof |
| `setup` (全流程配置) | User explicitly asks to "配置好 / 帮我装好 / 配好验收" and supplies SSH target | Edit user S2T Lua config + live runtime config, install remote S2T package, create dedicated remote tmux Claude session, verify and bind | Persistent + runtime + business verification |

Resolve `SKILL_DIR` from the directory containing this `SKILL.md` and always invoke helper scripts by absolute path (`python3 "$SKILL_DIR/scripts/probe_remote.py" ...`). Neovim's cwd is usually a user project, never the skill dir.

## 1. Input contract

Required:
- `ssh`: an IP (`192.168.31.67`) or an SSH alias (`Nuc`), or an explicit `user@ip`. Never guess a different host if this fails.

Optional:
- `user`: SSH login user. Default: `~/.ssh/config` `User` for `ssh`, else local username.
  - Critical: S2T passes `output.tmux.hosts[].ssh` **positionally** to `ssh` (`ssh ... alias remote_cmd`, no `-l`). If login needs a non-default user, set `hosts[].ssh` to `"user@ip"` (valid per S2T alias regex `^[%w][%w._@:%-]*$`) or a `~/.ssh/config` `Host` alias with `User`. Never put `-l user` or spaces inside `hosts[].ssh`.
- `nvim`: a pasted `@nvim-pilot {...}` identifier, pid, or socket. If omitted and exactly one local Neovim is in the relevant local tmux pane (e.g. pane with `nvim` in the target window), that one may be selected; if several plausible Neovim instances exist, stop and report candidates rather than picking the first.
- `session_name`: remote tmux session name to create (default `"s2t"`). Reuse an existing connected candidate when it matches user intent instead of spawning duplicates.
- `prefer_wired`: default `true` for `setup` — prefer a verified wired IP on the same host over a Wi-Fi IP (proves lower latency and symmetric wired routing).
- `allow_submit`: default `false` for `verify` unless user asked to test submit. In `setup` where user explicitly asked "配置好并验收", one harmless `submit` (`"hello"`) is allowed **only on the dedicated/new target after verifying its composer is empty**.
- `attach_window`: create a detached local tmux window attaching to remote tmux (default `false` unless user asks for a visible remote pane or wants left-local/right-ssh visual layout).
- `bind_current_tab`: bind the chosen target to the selected Neovim's current tabpage (default `true` in `setup` full flow, `false` in `verify` unless requested). Binding is per-tabpage.

## 2. Hard rules

1. Security flags are non-negotiable: never remove `BatchMode=yes` or `StrictHostKeyChecking=yes`, never auto-add unknown host keys. If host key fails or changes, stop and report `ssh-keygen -F <host>` evidence.
2. Never print or quote secrets: never output `bootstrap_token`, `control_token`, `agent_secrets`, `api_key`, private keys, or `settings.json` `env`/`hooks`. Probe scripts already redact to booleans, versions and ports; keep it that way.
3. Never disrupt user sessions: do not exit/kill/restart the user's existing Claude or ssh process in an existing local tmux pane (`%156`-style panes), do not clear drafts on sessions you did not create, do not steal window focus. Before `fill` on a pre-existing target, check remote composer is empty via `tmux capture-pane`; if non-empty, stop or use a dedicated test session.
4. Never replay an unknown-outcome delivery: on timeout / `unknown` / `accepted` receipt, treat outcome as unknown, inspect remote composer/transcript read-only, honor S2T `unknown_locks` (do not auto-retry or call `acknowledge_unknown` without explicit user instruction after inspection).
5. Live Neovim `exec_lua` rules:
   - Pin via `nvim-pilot` handoff rules (`resolve_instance` with both `pid` and `target` from a pasted identifier, `inspect_instance`, `connection_status`, `connect` with `expected={pid, servername}`, pin `connection_id` and verify `generation` before writes).
   - Run every Lua snippet through `generate-safe-nvim-lua`'s `lint_rules.py` preflight before sending (if installed). No `require` in `exec_lua` code — use `package.loaded[...]` and report `*_not_loaded` cleanly. No `vim.cmd`. Use `format="json"`, finite `timeout_ms`, and `interaction="observe"` with bounded inner `vim.wait` for async callbacks.
   - Separate Lua return, plugin callback and final business state. A callback receipt alone is not proof: verify remote pane/composer or transcript independently.
6. `setup` write authorization and backups: before writing, record target `connection_id`, `generation`, `pid`, `cwd`, config file sha256 and pre-change effective `output.tmux.hosts`. Do not restart user's Neovim (`hosts` changes hot-apply via `config.setup`); do not create git branches. If editing a config repo with its own `AGENTS.md` (e.g. space-vim requires `update_log.md` entries), follow it.
7. Repo deployment rule (`AGENTS.md` of S2T.nvim): this skill normally only edits user config and runs the remote lifecycle installer. If it ever edits `lua/s2t/output/claude_plugin/**`, `receiver/extensions/**`, `receiver/*.go` or receiver install scripts in a repo, run that repo's tests and `./scripts/install-receiver-plugins.sh` (and `build-receiver-hub.sh` for Go changes).

## 3. Common probes (all three modes)

Let `PROBE="$SKILL_DIR/scripts/probe_remote.py"` (read-only Python 3 stdlib):

```sh
# Local: ssh -G effective User/HostName/Port, route interface + hardware medium (ethernet/wireless), local tmux panes
python3 "$PROBE" local --ssh <ssh_target> [--user <user>] [--pretty]

# Remote over BatchMode + StrictHostKeyChecking: hostname, NICs & media, serving NIC, return route,
# tmux server/socket/panes, Claude processes & whether tty matches a tmux pane tty, helper/hub binary,
# plugin install/enable booleans, Hub authenticated /health (HMAC computed in memory, tokens never printed).
python3 "$PROBE" remote --ssh <ssh_target> [--user <user>] [--pretty]
```

Additional targeted read-only checks when needed:
- Prove an existing local pane's ssh is a given host: match local pane `pane_pid` → child `ssh` pid (`ps -o pid,ppid,tty,args`) → `lsof -nP -p <ssh_pid>` TCP local/foreign ports → remote `ss -tn state established "( sport = :22 )"` and `who` + remote `ps -o pid,ppid,tty,args` ancestry up to `sshd`. Do not rely on alias names alone.
- Host key identity across two IPs (e.g. Wi-Fi IP vs wired IP of the same box): compare `ssh-keygen -F <ip> -l -f ~/.ssh/known_hosts` fingerprints AND verify `facts.hostname` is the same host. Never assume two IPs are the same machine because they share a subnet.
- Check whether non-interactive SSH PATH has `claude`: remote shells often lack `~/.local/bin` in non-interactive PATH even though interactive `.zshrc` adds it. Use `~/.local/bin/claude` or export PATH when launching inside tmux.

Then read live Neovim runtime state using the snippets in `references/neovim-snippets.md` (config, `providers()`, bindings). Distinguish:
- **Default** (`lua/s2t/config/defaults.lua`: `tmux.enabled=false`, `hosts={}`)
- **Persistent user override** (user's `s2t.setup({...})` Lua file or `config.json`)
- **Runtime cache** (`package.loaded["s2t.config"].get()` — authoritative for current instance; a `require` without `setup()` can leave defaults)

## 4. Mode A: `doctor` (排查, read-only)

1. Identify and pin the target Neovim per `nvim-pilot` rules if runtime inspection is needed; run `probe_remote.py local` and `probe_remote.py remote` (try `ssh` as given; if IP fails but alias known, report both).
2. Read runtime `output.tmux` (`enabled`, `local_enabled`, `hosts`), `target.providers()` (`tmux_remote`, `hosts`, `runtime`), current tab binding, and `package.loaded` state.
3. Map findings using `references/pitfalls.md` (symptom → mechanism → exact fix). Common decisive combinations:
   - `providers.tmux_remote == false` with `hosts == []` → `hosts` not configured (S2T never auto-discovers an interactive `ssh` process in another tmux pane).
   - `probe_remote.py remote` exit 2 / `host_key_failed` / `ssh_auth_failed` → transport/key/host-key layer; not an S2T Hub bug.
   - Remote `helper_present == false` or `hub_binary_present == false` → remote receiver not installed (or uninstalled, leaving stale `claude-receiver.json` and stale tmux socket files). Fix: `:S2TRemoteInstall`.
   - Remote `claude.processes` non-empty but all `in_tmux == false` → Claude is running on plain SSH pts (check pane tty vs `/dev/pts/N`); S2T remote `list` only emits tmux targets (`location.type == "tmux"`). It cannot attach to or inject text into a bare ssh shell pane.
   - `tmux.server_running == false` → no tmux on remote helper socket (note stale socket files under `/tmp/tmux-<uid>/` do not mean a server is alive; `tmux ls` is authoritative). Also check `facts.tmux.configured_socket` vs what you probed.
   - Candidate appears with `receiver_status == "unregistered"` → Hub reachable, plugin not registered yet or failed: check `claude_plugin_enabled`, `hub.healthy`, Claude version supporting function hooks, trust dialog on pane screen, and allow a bounded re-poll (plugin may register seconds after Hub cold-start).
   - Wired/wireless confusion: read `local.route.medium` (Mac side), `facts.serving_interface.kind` (NIC owning destination IP on Nuc side), and `facts.return_route.kind` (Nuc's route back to client IP). Report all three plus any asymmetry.
4. Report with explicit labels `observed` / `inferred` / `unknown`, state which instance/pane/ports were verified, and give concrete remediation steps. Do not apply fixes in `doctor`.

## 5. Mode B: `verify` (校验)

1. Ensure Nuc-style remote candidate is `receiver_status == "connected"` via `target.list_candidates({ target_scope = "all" })`. Remember `remote_errors` may be non-empty for an offline secondary host without invalidating a connected target host.
2. If binding is part of the request: `target.bind(tabpage, chosen)` → `target.get(tabpage)` → `target.snapshot(tabpage)` (this creates `version` and `auth_id`, required by `dispatch.request`).
3. Run `dispatch.request` via `package.loaded` (snippet in `references/neovim-snippets.md`):
   - Default `fill` with a unique marker string (Chinese + digits, e.g. `"S2T 远端验收 <marker>"`), `timeout_ms=20000`. Verify callback `ok == true`, `status == "filled"`, `definite == true`, `result.request_id == handle.request_id`.
   - **Independent check**: capture remote pane on Nuc (`ssh ... 'tmux capture-pane -t <pane_id> -p'` or the local attached pane via tmux-mcp `capture-pane`) and grep for the marker near `❯`. Do not rely on `tail -n 20` alone — TUI bottom blank lines push composer/history upward. Verify no user message was added by `fill`.
   - If `allow_submit` is authorized: ensure composer is empty first (only clear a draft on a self-created test session via `C-u` and re-verify placeholder visible; on user sessions never clear — stop if non-empty). Then `dispatch.request` with `action="submit"`, harmless text `"hello"`, verify `status == "submitted"`, and confirm transcript shows `❯ hello` (typically with `Prompt from the s2t-claude-receiver plugin` marker) and empty composer.
   - Any `unknown` / `accepted` / timeout result: do not resend. Report `unknown_locks` state and read remote pane/transcript to establish actual state.
4. Re-run `probe_remote.py remote` to confirm `hub.healthy == true`, backend and capabilities include `tmux_v1`. Optionally run the offline-generated ASR check (`say -o` → `sox` → `doubao.transcribe_wav` in headless Neovim, then delete temp files) to verify Doubao ASR credentials/bridge; explicitly state that live human-microphone capture remains for the user.
5. Report three layers separately: binding/runtime config, dispatch receipts, independent remote screen/transcript evidence.

## 6. Mode C: `setup` (全流程配置)

Precondition: user explicitly authorized configuration writes and remote installation. State scope briefly (config file path, live instance pid/connection_id, remote install destination on the target host) before writing.

1. **Baseline & host selection**
   - Record pre-change file sha256 + live runtime `hosts` + pinned instance identity/generation.
   - Run `probe_remote.py local` and `remote` on user-supplied `ssh` (+ `user`). Collect facts: `facts.hostname`, interfaces (`kind` ethernet/wireless), serving NIC, return route.
   - If `prefer_wired` and `ssh` points to Wi-Fi: for each UP `ethernet` IPv4 on the same host, run `probe_remote.py remote --ssh <candidate_ip> [--user user]` and require: `ok == true`, `facts.hostname == original hostname`, same `user`, and matching SSH host key fingerprint in `known_hosts` (plus `StrictHostKeyChecking=yes` success). Pick that wired IP as `ssh_value`; otherwise keep original `ssh`.
   - Choose final `hosts` entry `{ ssh = <ip_or_user_at_ip_or_alias>, alias = <display_alias> }`. Validate `is_valid_ssh_alias(ssh_value)`. Choose a short friendly `alias` (e.g. hostname's brand or user's alias, avoiding collision with other entries' `ssh`/`alias`).

2. **Persist + hot-apply full `hosts` list**
   - Locate the Lua file that calls `require("s2t").setup` (inspect `debug.getinfo` on loaded config or search user config dir / space-vim for `s2t_conf` / `output.tmux`). Edit `output.tmux` preserving `enabled=true`, `local_enabled` and other fields.
   - `config.deep_merge` **replaces lists wholesale** (`vim.islist` branch in `lua/s2t/config.lua`). Therefore merge by `ssh` against existing runtime/file hosts and write/pass the **entire merged list**, never only the new host (passing only the new host wipes other machines).
   - Hot-apply in pinned Neovim via `package.loaded["s2t.config"].setup({ output = { tmux = { enabled = true, hosts = full_merged_list } } })` and verify `package.loaded["s2t.core.target"].providers()` reports `tmux_remote == true` and `hosts` contains all entries. No Neovim restart needed for `hosts` because `target.lua`/`ssh.lua` read `config.get()` per call.
   - Follow target config repo conventions (e.g. space-vim `AGENTS.md` `update_log.md` line).

3. **Install remote package (headless Neovim, non-blocking UI)**
   - Run in a separate headless Neovim using S2T repo's test init or runtimepath (do not block user Neovim UI with a long build/upload):
     - Call `require("s2t.config").setup({ output = { tmux = { enabled = true, hosts = full_merged_list } } })` first — a bare headless instance has `tmux.enabled=false` and `hosts={}` and fails locally with `host_not_configured`.
     - Call `require("s2t.output.ssh").remote_install(entry.ssh, { timeout_ms = 180000 }, cb)` and bounded `vim.wait`. Pass **`entry.ssh`** to `remote_install`/`remote_doctor` API: `ssh.host_config()` matches `host.ssh` only, not `alias` (the interactive `:S2TRemoteDoctor <alias>` user command resolves `alias` first). Record `ok`, `secrets_preserved`, `template_version`, `package_digest`, `restart_required`.
     - Run `ssh.remote_doctor(entry.ssh, ...)` afterwards. Remember `doctor` is read-only and does not start Hub: `hub_healthy=false` right after install is expected until `list` runs `ensure_hub`.

4. **Prepare Claude inside remote tmux on the effective socket**
   - Determine socket: remote `config.json` `output.tmux.socket` (`facts.tmux.configured_socket`) if set, else default tmux socket. Do **not** assume local `hosts[].socket` selects the remote socket — `ssh.list_candidates` does not send it; remote helper uses its own `configured_tmux_socket()`.
   - Call `ssh.list_candidates(entry, {}, cb)` once to auto-start managed Hub (`ensure_hub`) and verify `hub.healthy` (or `probe_remote.py remote` `hub.healthy`).
   - Prefer an existing `connected` candidate in a compatible tmux session if user asked to use an existing one. Otherwise create a **new dedicated** session (default `s2t`) on that exact socket with `PATH="$HOME/.local/bin:$PATH"` exported to tmux global env, working directory user's target dir (or `$HOME`), then send `claude` via `tmux send-keys` literal text + `Enter`. Never touch existing local pane `%156`-style foreground processes.
   - Inspect remote pane screen after a few seconds:
     - If `Trust this folder?` dialog appears: only confirm `Yes, I trust this folder` if user authorized operating in that directory on that host; note home folder trust lasts session-only. Otherwise report setup blocked on trust confirmation.
     - Ensure Claude reaches main prompt and verify version supports function hooks (project acceptance verified 2.1.353 and 2.1.358; 2.1.347 symlink had hook-loading issues). If `~/.local/bin/claude` symlink points to an old binary, use the newer binary path explicitly or report it rather than changing user's symlink silently.
   - Poll `ssh.list_candidates` or `target.list_candidates` in bounded 1s intervals (up to 30s total) for a candidate with `source=="ssh"`, `host==entry.ssh`, `receiver_status=="connected"`, `receiver_ready==true` and expected `actions`. A first poll showing `unregistered` right after startup is normal while Hub and function hooks handshake — do not kill/restart Claude during the first 15s just for `unregistered`. If still unregistered at 30s, restart Claude inside that dedicated tmux pane once (install reported `restart_required=true`) and poll again.

5. **Optional local view + bind + end-to-end verify**
   - If `attach_window`: create a non-focus-stealing local tmux window via `tmux new-window -d -t <session_id> -n <window_name> "exec ssh -t <wired_or_target_ssh> 'tmux attach -t <session_name>'"` and verify with tmux-mcp `get-pane-info` / `capture-pane` (local tmux-mcp only manages local tmux; remote tmux socket lives on remote host). Prefer `-d` via CLI because tmux-mcp `create-window` selects the window by default.
   - Bind current tab (`target.bind` + verify `target.snapshot` non-nil) if `bind_current_tab`.
   - Execute Mode B `verify` (`fill` marker + independent remote screen grep; `submit` only per `allow_submit`; doctor Hub health). Leave binding in place and report `<leader>sx` to clear, `<leader>st` to rebind (required on other tabs or after remote Claude restarts).
