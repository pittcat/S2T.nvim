# Plain SSH (`ssh_tty`) and Remote Status Fix — Acceptance Report

Date: 2026-12-28
Plan: `docs/plans/2026-12-28-2319-feat-ssh-tty-agent-targets-plan.md` (U1–U6)
Target host: `Nuc` (`pittcat-NUC10i7FNH`, Linux 6.11 x86_64 / `amd64`), OpenSSH alias `Nuc`.

## Versions and deployment

| Component | Before | After | Notes |
|---|---|---|---|
| Local Go Hub binary (macOS arm64) | `2.1.0` | `2.2.0` (`template_version=0.5.0`, `agent_extension_version=1.3.0`) | Built via `./scripts/build-receiver-hub.sh`; running managed local Hub restarted gracefully via signed `/control/shutdown` and now reports `2.2.0`/`0.5.0`/`1.3.0`. |
| Local plugins (`install-receiver-plugins.sh`) | — | Claude `0.5.0` OK; OMP `1.3.0` OK; Pi skipped (`cli_missing` on local PATH) | Both install and `--verify-only` report `RESULT OK`. |
| Remote Nuc managed install (`ssh.remote_update("Nuc")`) | Hub `2.1.0`, template `0.4.1`, ext `1.2.0` | Go binary `2.2.0` with `ssh_tty_v1`, template `0.5.0`, ext `1.3.0`, Claude plugin enabled, Pi extension `1.3.0` installed (`owned_by=s2t-nvim`) | OMP skipped because OMP CLI is not installed on Nuc. Second update reused existing Pi secret (`secrets_preserved=true`); Claude tokens and `agent_secrets` preserved. Remote `bin/s2t-remote.py` sha256 matched repo source (`43be8990…c4a09e`). |
| Skill `s2t-remote-target` | tmux-only assumptions | Adapted doctor/setup/verify | `./skills/install.sh` and `--verify-only` OK; installed in `~/.agents/skills` and `~/.claude/skills`. |

Upgrade note: `remote_update` reported `restart_required: true` because plugin template (`0.5.0`) and extension (`1.3.0`) versions changed. Nuc had **no running Agents before testing** (`~/.claude/sessions/` was empty), so no user Agent was restarted or interrupted; newly launched Agents load the upgraded receiver. Nuc's pre-existing tmux session (`s2t:$0`) and pre-existing SSH connections were left untouched.

## Offline and build gates (all PASS)

- `cd receiver && go vet ./... && go test -race ./...` on macOS — PASS.
- `GOOS=linux GOARCH=amd64` test binary executed on Nuc in an isolated `mktemp -d` (including real `/dev/ptmx` PTY, fake `sshd` session tree, foreground/background via `TIOCSPGRP`, PTY close/reuse, real Hub `register`/`controlRequest`/`poll`/`result` round-trip without mocks, and full pre-existing Go suite) — PASS. `GOOS=linux GOARCH=arm64 go build` — PASS.
- `nvim --headless -u tests/minimal_init.lua -l tests/run.lua` — `exit=0`, 0 `FAIL` lines, 46 `PASS` lines (all Lua unit/integration suites including `ssh` lifecycle section and `confirm`, plus external `hub_contract.py`, `plugin_js.py`, `remote_helper.py`, `plugin_deploy.py`, `bun tests/integration/agent_extensions.ts`, `claude_install.py --skip-real`, and `go test -race`).
- `PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s skills/tests` — 22 tests, OK.
- `./scripts/install-receiver-plugins.sh` and `--verify-only` — `RESULT OK` (re-checked at end).

## Live plain-SSH E2E on Nuc (no tmux used by test Agents)

Test Agents were started in fresh real OpenSSH PTY connections (`ssh -tt`) in an already-trusted working directory (`/home/pittcat/Dev/agent_tools`, `hasTrustDialogAccepted=true`). The Skill and plugin never created windows/sessions or typed keystrokes. Independent evidence came from Claude session transcript JSONL files (read-only user-message text counts) and the test client's own PTY display stream (for Pi `fill`).

| Check | Observed result |
|---|---|
| Read-only `status` never auto-starts Hub (KTD4/U1) | With remote Hub stopped and `S2T_TMUX_BIN=/nonexistent/tmux`: helper `status` returned `ok=true, hub_online=false, status="offline"`, omitted `hub` metadata, and remote Hub port remained closed afterwards (also for `status` without target). |
| `list` with no usable tmux binary | Helper `list` with `S2T_TMUX_BIN=/nonexistent/tmux` returned `ok=true` and both `ssh_tty` candidates (`provider_error` unset). Default `list` also listed them alongside existing tmux host state. |
| Two plain SSH Claude instances in same cwd | Discovered as `Nuc · SSH · pts/4 · Claude · 157b0bed` and `Nuc · SSH · pts/13 · Claude · d789d1ea` (`source="ssh"`, `location` keys exactly `location_id,tty,type`, no `pane_id`). |
| U1 target detail vs local Hub state | `targets.info` on A showed `接收状态: 已连接（远端 Hub 已核验） [ok]`, `远端 Hub: backend=go version=2.2.0`, metadata-only preview note, and generation/actions from the same remote response. Local `receiver_manager.inspect` calls during `M.info`: **0**. Local Hub state for A differed (`disabled`/not registered). No `port=` or local port printed. |
| Metadata-only preview & pre-send revalidate | `preview` returned `status="ok", metadata_only=true, background=false, flashed=false` (`visible` omitted, not fake `false`). `revalidate` returned `ok=true` with exact generation and Hub actions. |
| Background pause vs process gone (SIGSTOP/SIGCONT on test process group) | Stopping B's group produced `status="backgrounded"`, `reason="not_foreground"`, `foreground=false`, `live` retained; `revalidate` failed `ok=false, reason="not_foreground"` with zero body write. `SIGCONT` recovered `status="ok"` with the **same generation** and **same `location_id`** (`same_location_id_after_resume=true`). |
| `fill` stays in composer + draft protection | `dispatch.request` `fill` on A returned `status="filled", definite=true` with correlated `request_id`; after 3s session A transcript contained **0** user messages with the fill marker (did not submit). A second `fill` on A was refused with `draft_present`, `definite=true` (existing draft not overwritten). |
| Authorized `submit` produces exactly one message, isolated per target | `submit` on B returned `status="submitted", definite=true` with correlated `request_id`. B's transcript contained **exactly 1** user message with the marker (re-counted 6s later); A's transcript had **0** for B's marker. |
| Disconnect rejects old binding | Closing B's SSH PTY removed B from Hub `/status`; sending with old B binding failed pre-body `status="failed", definite=true, code="session_not_registered"` with **0** writes to A or B. |
| Reconnect with real TTY number reuse + reselect | New login C reused the **exact same TTY path `/dev/pts/13`** as old B, got a different `location_id` and session, and old B binding remained rejected while C was live. Fresh `list` + `bind` on C allowed `fill` (`filled`, still 0 unsubmitted user messages in C transcript). |
| Pi live registration, preview, revalidate and `fill` | Pi `0.67.6` on a plain SSH PTY registered as `Nuc · SSH · pts/4 · Pi · 01a2bd5c` (`location.type="ssh_tty"`, declared `fill`+`submit`, `receiver_status="connected"`). `revalidate` `ok=true` (generation 4), metadata-only preview. `fill` returned `filled` with matching `request_id`, marker text was observed on Pi's own terminal output stream, and **0** user messages were written to Pi session files. |
| Skill probe doctor live | `probe_remote.py remote --ssh Nuc` reported Hub healthy `2.2.0` (`template_version 0.5.0`, `agent_extension_version 1.3.0`), `ssh_tty_v1` capability, Claude receiver `present=true/version=0.5.0/plugin_enabled=true`, Pi receiver `present=true/owned=true/template_version=1.3.0`. Output contained none of the secret keys/values checked. |

All test SSH PTYs, Claude/Pi processes and helper probes were cleaned up. Post-check confirmed `~/.claude/sessions/` empty of test processes, no leftover test `claude`/`pi` processes, and `tmux list-sessions` unchanged (`s2t:$0`). The upgraded managed Hub on Nuc was left running and healthy (`2.2.0`).

## Items intentionally not run live on Nuc (covered offline)

- **OMP live session**: OMP is not installed on Nuc. `omp` registration, `ssh_tty` target matching, foreground/background gating and replacement isolation are covered in Go tests (`hub_test.go`/`ssh_tty_test.go`), TS extension tests (`agent_extensions.ts` for `pi` and `omp`), and Python helper tests.
- **Live post-body receipt loss on a real Agent**: not injected on a real LLM composer to avoid leaving an uncertain duplicate prompt. Unknown-receipt handling (`receipt_lost`, `definite=false`, no automatic retry, target-scoped lock isolation) is covered by offline fault tests (`tests/integration/ssh.lua`), real Hub dropped-connection tests (`remote_helper.py` verified `/request` attempted once and returned `unknown`/`receipt_lost`), and Go Hub timeout tests.
- **Live simultaneous registered tmux Agent + `ssh_tty` Agent on the same host**: Nuc's pre-existing tmux pane held only a shell (not a registered Agent) and was left untouched. Dual-location listing, mixed-host partial tmux errors and tmux-down TTY survival are covered in `tests/integration/ssh.lua` and `tests/integration/remote_helper.py`.
- **Rollback note**: `s2t-remote.py` lifecycle `secrets_preserved` now means "all pre-existing `agent_secrets` entries are still present and unchanged" (newly added agent secrets no longer make the flag `false`). Rollback follows the package lifecycle's built-in restore and `:S2TRemoteUninstall` preserves state/credentials.
