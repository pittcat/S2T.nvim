# Local and SSH tmux Targets — Acceptance Guide

This document describes how to execute and review the U7 Verification Contract
(V1–V11) for local tmux and SSH tmux targets. The concrete evidence from the
2026-12-19 run lives in `docs/acceptance/20261219-tmux-targets/report.md`.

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

# Local receiver plugin deploy + verification
./scripts/install-receiver-plugins.sh
./scripts/install-receiver-plugins.sh --verify-only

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

## Rollback and cleanup

- On any cross-send, duplicate, credential leak or protection failure stop
  delivery, disable tmux targets, keep unknown-result requests for review,
  restore the previous matching hub/plugin/extension with the deployment script
  and re-verify, then re-run cmux and local regressions.
- Clean only resources created for the round: stop test Claude/Pi/OMP sessions
  and test tmux servers, remove temporary audio/session copies/helper temp dirs,
  restore test-host config backups, and never commit raw logs or credentials.
