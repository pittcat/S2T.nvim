# Local and SSH Targets (tmux + plain SSH terminals) — Acceptance Guide

This document describes how to execute and review the U7 Verification Contract
(V1–V11) for local tmux and SSH tmux targets, plus plain interactive SSH terminal
(`ssh_tty`, `source = "ssh"`, Hub capability `ssh_tty_v1`) targets from the
2026-12-28 plan. The concrete evidence from the 2026-12-19 run lives in
`docs/acceptance/20261219-tmux-targets/report.md`.
The 2026-12-28 `ssh_tty` run report lives in
`docs/acceptance/20261228-ssh-tty/report.md`.

## Evidence classes

| Class | Meaning | Allowed in acceptance |
|---|---|---|
| `LIVE-MIC` | Real microphone + real Doubao ASR + real Neovim confirm window | Primary live round |
| `REPLAY-ASR` | Isolated recorder replays the fixed `hello` WAV through real Doubao ASR and the real Neovim confirm window | Allowed for the remaining combinations; must be labelled |
| `SYNTHETIC` | Synthetic WAV + simulated ASR / protocol fixture | Offline regression only; never counted as live |
| `OFFLINE` | Unit/integration tests with fake transport or real tmux + protocol fixtures | Code gate only |

Every round must record the commit, client/version, host alias, tmux server
generation (`server_pid` + server start), pane id, native session id, initial
draft and independent user-message count, action (`fill`/`submit`), matched
request id/receipt, A/B/C message deltas, focus/visibility observations, and
evidence paths. A row with missing evidence, wrong ASR text (only
case-insensitive `hello` after stripping surrounding whitespace and trailing
punctuation is valid), or a missing control is `BLOCKED`, never `PASS`.

## CLI and offline gates

```sh
# Offline: Neovim headless suite (no cloud access)
nvim --headless -u tests/minimal_init.lua -l tests/run.lua

# Go hub tests (after scripts/build-receiver-hub.sh when Go hub changed)
cd receiver && go test ./...

# Build local Go hub first (when Go hub changed), then local receiver deploy + verification
./scripts/build-receiver-hub.sh
./scripts/install-receiver-plugins.sh
./scripts/install-receiver-plugins.sh --verify-only

go -C receiver test -race ./...
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s skills/tests

# Replay/live acceptance round (example: local tmux background Claude)
python3 tests/e2e/tmux_voice.py --mode replay --action fill \
  --session-id <claude-session-id> --tmux-socket <tmux-socket-name> \
  --audio-file /tmp/s2t-hello.wav \
  --control-session-id <control-claude-session-id>

# Real microphone round: say "hello" during --live-seconds
python3 tests/e2e/tmux_voice.py --mode live --action submit \
  --session-id <claude-session-id> --tmux-socket <tmux-socket-name> \
  --control-session-id <control-claude-session-id>
```

Remote host lifecycle (explicit alias; no auto discovery):

- `:S2TRemoteDoctor [host]` read-only system/arch/Python/tmux/Hub/plugin report.
- `:S2TRemoteInstall [host]` cross-builds the Go hub for the reported OS/arch,
  transfers the verified package over SSH stdio, stages/switches, checks
  versions and keeps credentials/agent secrets.
- `:S2TRemoteUpdate [host]` same verified path; failure restores previous files.
- `:S2TRemoteUninstall [host]` revokes/shuts down the owned managed hub when no
  other client needs it, removes only owned files, preserves state/credentials.

## V1–V11 matrix summary

The full per-combination table and results are in the run report. Required
positive coverage is: every provider (cmux, local tmux, SSH tmux) × both hub
backends (Python, Go) for Claude; all three providers with Go hub for Pi and
OMP; fill and submit rounds; detached/background delivery; nested cmux+tmux
dedupe with `%3` on multiple servers/hosts; two-tab temporary Tab switching and
Clear; draft/busy rejection for every client; AE2 exit/pane/server/session
replacement; offline host timeout and multi-host routing; fault injection
before/after the body boundary (AE3); update rollback and uninstall with
control host checks; disabled-target local copy/paste/cancel.

## Plain SSH terminal (`ssh_tty`) acceptance matrix

Prerequisites on the Linux remote host: remote package updated via `:S2TRemoteInstall` /
`:S2TRemoteUpdate` so Go Hub has `ssh_tty_v1` and helper reports `helper_capabilities`
containing `ssh_tty_v1` and `read_only_status_v1`; host alias present in `output.tmux.hosts`
with `output.tmux.enabled = true`. Receiver plugin/extension must be upgraded on the
remote host; already running Agents may need a user-driven session restart/reload to
load the new receiver — never restart or kill user Agents automatically during acceptance.

| Scenario | Steps | Pass criterion |
|---|---|---|
| Plain SSH (no remote tmux server) | Start Claude (and Pi/OMP where installed) in a plain interactive SSH shell with `tmux` stopped/unused; open `:S2TTarget` | Target appears as `<host> · SSH · pts/N · <Agent> · <8-char>` with `location.type = "ssh_tty"` and no `pane_id`; `list` works even with `tmux` binary/socket unavailable for the TTY branch |
| Fill and authorized submit | Bind target; Ctrl-S fill unique marker, then Enter submit | Fill stays in target composer only; submit produces exactly one user message; receipts have matching `request_id` and `target_version` |
| Two terminals, same cwd | Run two Agents on two SSH pts in the same directory; bind each to a separate tabpage | Labels differ by TTY/session short; Ctrl-S/Enter affect only the selected target; no session/window/pane created |
| Dual path (SSH TTY + tmux) | Same host has both plain-SSH Agent and tmux Agent | Both appear once; stopping remote tmux server does not remove `ssh_tty` candidates |
| Detail status truthfulness | Make local Hub and remote Hub have opposite states; run `:S2TTargetInfo` | SSH detail matches remote Hub (`ok`/`unregistered`/`offline`/`identity_stale`/`backgrounded`/`capability_blocked`), never prints local Hub port, never auto-starts remote Hub |
| Reconnect / TTY reuse | Disconnect SSH session, reconnect and obtain the same `/dev/pts/N` number | Old binding rejected (`target_mismatch`/`identity_stale` or definite pre-body failure); zero writes to new occupant; reselecting restores |
| Background / foreground | Ctrl-Z or switch foreground process group on target terminal | Session stays live (`live=true, foreground=false`), delivery paused with `not_foreground` (definite, no unknown lock); foreground return resumes same identity |
| Unknown receipt | Interrupt receipt after body write on one target | Unknown lock retained on that target identity only; no automatic retry; other tab/targets unaffected |
| Mixed versions | Old remote Hub/helper paired with new Neovim, or new helper with old Hub | tmux targets still list; missing `ssh_tty_v1` reported as `hub_ssh_tty_unsupported`; old helper `unsupported_op` on `status` surfaces explicit upgrade prompt |

Every tmux regression/acceptance command must use an explicit isolated tmux socket
(`-L` or `-S`) and subprocess env without inherited `TMUX`/`TMUX_PANE`; never run write
operations against the user's default tmux server. Plain SSH acceptance must be run with
no remote tmux server required. Record whether live delivery and independent evidence
(both receipt and independent screen/human confirmation) passed separately — discoverable
is not the same as delivered. If finishing acceptance would require interrupting a real
user Agent session, leave that session running and record the item as unverified.

## Rollback and cleanup

- On any cross-send, duplicate, credential leak or protection failure stop
  delivery, disable tmux targets, keep unknown-result requests for review,
  restore the previous matching hub/plugin/extension with the deployment script
  and re-verify, then re-run cmux and local regressions.
- Clean only resources created for the round: stop test Claude/Pi/OMP sessions
  and test tmux servers, remove temporary audio/session copies/helper temp dirs,
  restore test-host config backups, and never commit raw logs or credentials.
