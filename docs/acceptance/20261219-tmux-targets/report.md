# Local and SSH tmux Targets — Acceptance Report (20261219-tmux-targets)

- **Run ID**: `20261219-tmux-targets`
- **Date**: 2026-12-19 (Asia/Shanghai)
- **Starting commit**: `0e13bd6e8138653571a0d39eeb60886cc00793db`
- **Branch / remote**: `main` → `origin/main` (`https://github.com/pittcat/S2T.nvim`)
- **Local host**: macOS 15.7.3 (arm64), tmux 3.6a, Python 3.14.7, Node v24.22.1, Go toolchain, sox 14.4.2, Claude Code 2.1.353, OMP 19.8.2, Pi CLI **not installed**, cmux CLI present.
- **Remote test host**: SSH alias `Nuc` (`pittcat-NUC10i7FNH`, Linux x86_64, tmux 3.4, Python 3.12.7, Claude Code 2.1.347, Pi/OMP **not installed**, Node v20.16.0). Reachable with `BatchMode=yes` and existing host-key trust.
- **Evidence class legend**: `LIVE-MIC` = physical microphone capture (here an acoustic TTS `hello` cue played through the built-in MacBook speakers into the real default microphone — not an isolated recorder) + real Doubao ASR + real Neovim confirm window; `REPLAY-ASR` = isolated recorder replays a fixed `hello` WAV through real Doubao ASR and real Neovim confirm window; `OFFLINE` = unit/integration/protocol fixtures; `SYNTHETIC` = synthetic TTS/simulated ASR or protocol simulator only. Only `LIVE-MIC`/`REPLAY-ASR` + real receiver/client observations are counted for live delivery rows; offline-only or simulated rows are never marked as live PASS.

## 1. Delivery commits (each pushed and verified on origin/main)

| Unit | Commit | Purpose |
|---|---|---|
| U1 | `5d738603405522ca1bea88dfee7e7ebc648b2412` | Provider routing/config/identity keys |
| U2 | `4b665e64d72adf7c3166ca48c3fdb007677e10a9` | Local tmux provider + Python/Go hub tmux verification |
| U3 | `ba5f2851b5016801281f35520d6041d1afb7598c` | Picker/confirm/doctor tmux host & background presentation |
| U4 | `9a7801f1cef023f851fe7b6cea16d9562333af75` | SSH stdio helper transport + remote candidate/revalidate |
| U5 | `3fcb41d55afb0a5de7c7ea23929b5bd46cb26185` | Remote lifecycle, package transfer, rollback, commands |
| U6 | `0693e4896f4805171e58d9fd2a402a75ff555541` | Pi/OMP extension 1.2.0 + Go tmux multi-agent + Python explicit unsupported |
| Fix U2 | `0298ae9ce4be4d9f75a1adf924e7afc25e621b72` | Claude real hook `$.env.get` tmux locator + plugin template 0.4.1 |
| Fix U1 | `8478e6919c282ee25d57aa87cecb2352dcd65aeb` | `deep_merge` empty-map override regression (credentials/defaults) |
| Fix U4 | `f162a4d0e5f1cd5380ebf349cfe7abed05c39cfc` | Short SSH ControlPath + timeout channel cancellation |
| Fix U5 | `ea7eeb0a36c54a9065088153b188ccd0e0618c9f` | Find `~/.local/bin/claude` in non-interactive SSH installer |
| U7 | `4b46eb21d727b00b083eef97e0ad18d2d72e9bcf` | Acceptance harness/docs/evidence + final report |
| U7 live evidence | `39ee32a88004af34e5e5061efe8a57de635389cc` | Acoustic cue live-mic harness support, local/SSH Claude live fill+submit evidence, updated PASS/BLOCKED report |

## 2. Offline, deployment, and remote lifecycle gates

| Gate | Result | Evidence summary |
|---|---|---|
| Neovim headless suite `nvim --headless -u tests/minimal_init.lua -l tests/run.lua` | **PASS** | Final run after all fixes: all registered suites PASS; expected SKIPs only `cmux` offline probe (`S2T_CMUX_PROBE` unset) and live cmux (`S2T_CMUX_LIVE` unset). New/updated suites: target unit + provider routing + picker tmux rows; dispatch unit + tmux identity + boundary timeout; tmux unit; ssh integration (simulator faults, AE3, timeouts, real local lifecycle bootstrap); remote helper protocol/real-helper/lifecycle; hub contract Python & Go (`tmux_targets`, `tmux_multi_agent` on Go); plugin JS incl. host-env tmux location; plugin deploy incl. cross-build script/constants; agent extension TS/rendered/location; agent_extensions Lua incl. single-side uninstall; `go test -race ./...`. |
| Go tests `cd receiver && go test ./...` | **PASS** | Includes tmux routing hooks, socket validation, capabilities advertisement, existing auth/concurrency/drain/race tests. |
| Go hub build `./scripts/build-receiver-hub.sh` | **PASS** | Built local `bin/s2t-receiver-hub`; `version` reports `backend=go protocol=2 template_version=0.4.1 agent_extension_version=1.2.0 capabilities=[signed_auth,long_poll,drain,challenge,multi_agent_v1,tmux_v1]`. |
| Local deploy `./scripts/install-receiver-plugins.sh` + `--verify-only` | **PASS with skip** | Claude plugin 0.4.1 installed/verified; OMP extension template 1.2.0 installed/verified; `pi` skipped `cli_missing` (local Pi CLI absent). Running managed Go hub restarted to 0.4.1/1.2.0 before verification. |
| Remote install (real SSH `Nuc`) | **PASS (REAL-SSH)** | Cross-built linux/amd64 package digest `92abfc0d…a8a2e8e7`; streamed via bootstrap; installed private `0700/0600` files, ownership marker, state file, Claude plugin; returned `secrets_preserved=true`; evidence `evidence/remote-nuc-lifecycle.json`. |
| Remote update (real SSH `Nuc`) | **PASS (REAL-SSH)** | Repeated update succeeded, same digest, `secrets_preserved=true`, old active dir cleaned; hub stayed healthy/on-demand. |
| Remote doctor (real SSH `Nuc`) | **PASS (REAL-SSH, read-only)** | System linux/amd64, Python 3.12.7, tmux 3.4; installed=true, files_private=true, hub binary version 0.4.1/1.2.0, hub_state_present=true, hub_healthy=false (not running), claude_plugin=true, restart_required=false; no files modified. |
| Remote uninstall (real SSH `Nuc`) | **PASS (REAL-SSH)** | Removed `claude_plugin`, `bin/s2t-remote.py`, `bin/claude_receiver_hub.py`, `bin/claude_plugin`, `bin/s2t-receiver-hub`; state file and control/bootstrap tokens preserved; managed hub shutdown; warnings empty. |
| Remote update failure rollback | **PASS (OFFLINE)** | `tests/integration/remote_helper.py::lifecycle` simulates incompatible binary/tamper/non-owned/arch failures: old binary/hash/marker/secrets restored; real cross-host rollback injection not executed (see V10). |

## 3. Acceptance matrix V1–V11

Status rules: a row is PASS only when every listed combination/round has the required real delivery evidence. Missing clients/hosts/microphone evidence is BLOCKED; offline-only coverage is explicitly labelled and cannot turn a live row green.

| ID | Evidence class | Combinations / rounds | Request correlation / receipt | A/B/C message deltas & drafts | Focus / visibility | Evidence | Status |
|---|---|---|---|---|---|---|---|
| V1 | LIVE-MIC + REPLAY-ASR + OFFLINE | Local tmux and SSH tmux (Nuc) Claude live fill+submit **PASS** on **both Go and Python hubs** (4 provider/backend groups × 2 rounds): real mic acoustic cue → real Doubao ASR → real Neovim confirm → local/SSH helper → hub/plugin → Claude 2.1.353 TUI (detached). Remote Python helper advertised capabilities without `multi_agent_v1` and with `tmux_v1`; remote Go advertised both. cmux Claude Go/Python live groups still **BLOCKED** (cmux socket unavailable). | Go: local fill `d91e41f5…`, submit `9890520e…`; SSH fill `dd80298c…`, submit `df5d9e47…`. Python: local fill `68567a6a…`, submit `dedb4491…`; SSH fill `1c22421b…`, submit `b808d464…`. All matched rid/action; definite=true. | Go local submit target 0→1/control 0→0; Go SSH submit target 0→1/control 0→0; Python local submit target 0→1/control 0→0; Python SSH submit target 0→1/control 0→0; all fills target 0→0 and control drafts unchanged. | Detached background panes on local and SSH; confirm border host/terminal/client/state + 后台; no focus changes. | `evidence/local-claude-{go,python}-{fill,submit}-live-mic.json`, `evidence/ssh-nuc-claude-{go,python}-{fill,submit}-live-mic.json` | **BLOCKED** (8 of 12 V1 group/rounds live PASS; only cmux Go/Python live groups missing) |
| V2 | OFFLINE | Pi/OMP × cmux/local tmux/SSH tmux Go hub: offline contract `tmux_multi_agent` (Go real tmux Pi+OMP, fill/submit, cross-pane/agent/generation rejection, cross-agent result rejection) PASS; extension TS/Lua guards PASS. Live Pi/OMP: **BLOCKED** (local Pi CLI missing; local OMP 19.8.2 not exercised in live TUI; remote Pi/OMP absent). Python backend explicitly refuses Pi/OMP (`agent_backend_unsupported`) tested. | Offline real-tmux contract: pi fill `tmux-pi-fill` filled, omp submit `tmux-omp-submit` submitted; wrong-agent/wrong-pane/missing-generation requests rejected `target_mismatch`; cross-agent result token rejected. | Offline contract: pi delivered count 1, omp 0 then omp 1, pi unchanged; extension guards preserve draft/attachments/queue/dialog states. | Offline tmux panes same-named windows, separate panes; no live focus run. | Offline suite logs; `tests/integration/hub_contract.py`, `agent_extensions.ts/.lua` | **BLOCKED** |
| V3 | LIVE-MIC | 4 groups × fill/submit **PASS**: local tmux detached, SSH tmux detached (both on Go/Python hubs), plus local tmux other-window attached and SSH tmux other-window attached (Go hub; target pane `window_active=0`, `pane_active=1`, `session_attached=1`). After both other-window rounds attached count stayed 1 and active window remained `other` (focus/window unchanged). | Local other-window fill `3690c147…` filled, submit `10d61807…` submitted; SSH other-window fill `5de12b23…` filled, submit `e142546c…` submitted; detached rounds same as V1 all matched definite=true. | Other-window submit: local target 0→1, control 0→0; SSH target 0→1, control 0→0; other-window fills target 0→0 and drafts `Hello.`; detached rounds target/control deltas as V1. | Attached session stayed on window `other`; target window remained non-active/background; confirm border showed host/terminal/client/state + 后台; no attach or focus change. | `evidence/local-claude-go-{fill,submit}-otherwindow-live-mic.json`, `evidence/ssh-nuc-claude-go-{fill,submit}-otherwindow-live-mic.json`, detached live evidence files, `tests/unit/tmux.lua` | **PASS** |
| V4 | OFFLINE | Nested cmux+tmux dedupe unit tests PASS (same session row prefers tmux, outer cmux suppressed); live cmux embedded tmux with two servers/hosts each `%3` + `f` hint not executed. | Offline candidate identity keys distinct for same pane `%3` on local vs HostA/HostB; preview hint uses `display-message` only. | No cross-target change assertions in unit tests. | Offline tests assert preview/status hint uses no select/attach/focus commands; live focus not measured. | `tests/unit/tmux.lua`, `tests/unit/target.lua` | **BLOCKED** (live cmux+tmux control not run) |
| V5 | OFFLINE | Two-tab bindings, temp Tab target, Clear/close revocation and old-popup rejection PASS in NUI integration tests (real Neovim + NUI popup, mocked dispatch/target transports); live two-tab voice rounds not run. | Offline confirm test: temp Tab same-pane ssh target dispatched `HostB`, next confirm restored default; stale popup after Clear rejected `authorization_revoked` with body editable. | Offline assertions: default binding version unchanged; stale popup keeps body; no inflight request after Clear. | Offline real NUI focus/keymap tests PASS. | `tests/integration/confirm.lua`, `tests/unit/target.lua` | **BLOCKED** (offline only) |
| V6 | OFFLINE | Draft/busy/queue/dialog/attachments protection for Pi/OMP extension PASS in TS tests; Claude plugin/hub draft/busy guards PASS in plugin JS/hub contract; live real-client two-action rejection matrix not executed. | Offline rejects: `draft_present`, `busy`, `capability_blocked`, `unsupported_action`; receipts matched and no false success. | Offline draft remains unchanged, no extra writes/messages; local control pane observed draft `Hello.` preserved across target submit (live correlated observation, not a rejection attempt on control). | Offline no focus change; live rejections not run. | Offline suite logs; local submit evidence control pane | **BLOCKED** (live rejection matrix not run) |
| V7 | OFFLINE (real tmux contract) | Real tmux contract (both hubs) PASS: shell takeover after agent exit rejected, replacement session in same pane rejected old target and new target delivered once, server restart invalidated old generation, stale server PID rejected, spoofed registration rejected `pane_mismatch`; live recording rounds for AE2 not run. | Hub contract negative requests returned definite `target_unavailable`/`target_mismatch`/`pane_mismatch`; new session fill/submit matched its rid. | Contract: old target delivered 0; replacement delivered 1; shell pane received no text (`capture-pane` unchanged); old session events unchanged. | Tmux shell pane foreground/ancestry verified; no full live UI capture. | Offline suite `hub_contract.py` `tmux_targets`; `tests/unit/tmux.lua` | **BLOCKED** (real-tmux contract PASS, live recording round not run) |
| V8 | OFFLINE (simulator) | Simulated SSH slow host timeout (120ms) with local tmux + fastHostA succeeded under 1.2s; slow host child cleaned; remote-only host routing distinct keys; no live two-SSH-host + offline-host run (only one Linux test host exists). | Simulated helper responses correlated by rid/host instance; cross-host same pane `%3` requests never cross-delivered. | Offline: HostA fill only in A messages, HostB submit only in B messages. | Local candidate remained selectable during slow-host timeout; focus not measured live. | `tests/integration/ssh.lua` | **BLOCKED** (offline simulator only; no second real SSH host) |
| V9 | SIMULATED PROXY + OFFLINE | Test SSH protocol proxy (`tests/fixtures/fake_ssh.py`) injected pre-body disconnect (drop before ready, host-key/missing/garbage/oversize/rid/not-ready) and post-body disconnect/lost receipt/mismatched/delayed receipt; real helper localhost channel tests cover verify-before-deliver/length/op limits. Per plan V9 explicitly calls for a test proxy; simulation evidence is labelled separately from real host rounds. | Pre-body: zero body writes, definite failures. Post-body drop receipt `receipt_lost` unknown; normal reviewed retry one delivery; mismatched receipts `receipt_mismatch` unknown; delayed success after timeout did not overwrite new request. | Host message deltas: 0 pre-ready, 1 lost receipt, 1 delayed receipt before explicit reviewed retry (2 after retry); redirect retry blocked `unknown_requires_review`; no auto replay. | Revalidate after lost receipt reported target live; channel child pids cleaned after timeout; no replay. | `tests/integration/ssh.lua`, `tests/integration/remote_helper.py` | **PASS** |
| V10 | REAL-SSH + OFFLINE | Real `Nuc` install, repeated update, read-only doctor, real update-failure rollback (bad Linux/amd64 package with wrong Go version `template_9.9.9`), and uninstall all **PASS**; isolated lifecycle tests cover state secret preservation, incompatible arch, tampered package, non-owned refusal/rollback. Control host `orb` checked unchanged (no owned bin); local deploy verify `RESULT OK`; `pi` CLI noted skipped. | Rollback response `ok=false code=binary_version_incompatible error=template_9.9.9 rolled_back=true rolling_back_to=7b523232…`; resumed binary/digest marker unchanged and old binary version verified 0.4.1/1.2.0; uninstall removed only owned files. | Credentials and state tokens preserved across install/update/rollback/uninstall; unrelated `other-tool` extension preserved in isolated test; rollback restored old files/hash/secrets. | Hub shutdown on uninstall true; read-only doctor left files unchanged. | `evidence/remote-nuc-lifecycle.json`, `evidence/remote-nuc-real-rollback.json`, `tests/integration/remote_helper.py`, `plugin_deploy.py` | **PASS** |
| V11 | REPLAY-ASR | Disabled all target providers: real recording replay → real Doubao ASR (`Hello.`) → real Neovim local confirm; copy (`y`) yielded clipboard `Hello.` with source buffer unchanged; cancel (`q`) left buffer unchanged; Enter paste inserted `Hello.` at cursor (`IHello.NITIAL`); target snapshot remained `nil`. | No target dispatch/receipt path invoked; providers disabled so no cross-host requests. | Source buffer unchanged on copy/cancel, expected insert on paste. | Local popup behavior/keymaps unchanged. | `evidence/v11-disabled-local.json` | **PASS** |

### Matrix conclusion

V1–V11 are **not all green**. Only V11 is fully verified with live Neovim/ASR
replay behavior; local tmux Claude fill/submit (Go hub, detached background,
real ASR replay, real receiver/Claude TUI, transcript/A-B/C checks) passes as
partial evidence for V1/V3. All other live combinations are **BLOCKED** for
missing real microphone utterances, missing Pi CLI/local-remote Pi/OMP live
clients, missing cmux live workspace matrix, remote Claude Code 2.1.347
function-hook compatibility (remote target unregistered), absence of a second
real SSH host, and unexecuted real cross-host failure/rollback injections.
Offline gates and real Nuc lifecycle operations pass and are listed separately
above; they are not counted as a substitute for blocked live rows.

## 4. Live procedure observations (sanitized)

### 4.1 Local tmux Claude (REPLAY-ASR, Go hub, detached background)
- Preparation: dedicated tmux server `-L s2t-live`; two Claude Code 2.1.353 panes (`%0` fill/control, `%1` submit) in `/Users/pittcat` (background detached, `visible=false`), managed Go hub rebuilt/deployed 0.4.1 template / 1.2.0 extension, plugin 0.4.1 user-scope cache.
- ASR: fixed `hello` WAV replayed via isolated recorder command → real Doubao ASR returned `Hello.`; only case/trailing-punctuation normalization applied; confirm popup text/history record exactly `Hello.`.
- Fill round: waited 3s before action; pre-confirm dispatch count 0; confirm border top `待确认 | 本机 · claude-live · cd · %0 · claude-live:cd.%0 · claude · b64fa5bf`, bottom included fill/submit/cancel hints; Ctrl-S resulted in `filled` definite=true; target Claude TUI input showed `Hello.`; target transcript user messages stayed 0; control unchanged.
- Submit round: fresh clean Claude session `%1` session `360f96e8-…`; waited 3s with 0 dispatches; pressed Enter twice; second Enter logged `提交进行中，已屏蔽重复确认`; receipt `submitted` definite=true request `ded54292-…`; independent transcript `~/.claude/projects/-Users-pittcat/<session>.jsonl` gained exactly one user message content `Hello.` (0→1); control pane `%0` retained draft `Hello.` and transcript remained 0 messages.
- Harness rerun: `tests/e2e/tmux_voice.py --mode replay --action fill ... --control-session-id ...` PASS with target user delta 0, control delta 0, pre-confirm dispatch 0, receipt `a7acb204-…` filled.

### 4.2 Remote Nuc lifecycle and live SSH Claude rounds
- **Python hub live rounds**: repeated remote package install with remote `config.json` selecting `backend="python"`; helper started Python hub (capabilities `signed_auth,long_poll,drain,challenge,tmux_v1`, no `multi_agent_v1`); two remote Claude 2.1.353 detached panes completed live mic fill (`1c22421b…` filled, target 0→0) and submit (`b808d464…` submitted, target 0→1, remote control 0→0). Then remote uninstall removed owned files and deleted test config; local Python hub switch also completed local live fill/submit (`68567a6a…`, `dedb4491…`) before restoring Go hub. Evidence files `local-claude-python-{fill,submit}-live-mic.json`, `ssh-nuc-claude-python-{fill,submit}-live-mic.json`.
- Real SSH lifecycle install/doctor/update/uninstall passed as recorded in §2 and `evidence/remote-nuc-lifecycle.json`; remote Go binary version reported Linux/amd64 0.4.1/1.2.0; state and tokens preserved; uninstall shut down hub and removed only owned targets; temporary remote tmux sessions, debug log, test directory, and test `.claude.json` trust entry were cleaned.
- Deployed `claude` symlink on Nuc pointed to 2.1.347, whose debug hook log showed only command hooks and no function-hook module loading even after receiver package install; a fresh 2.1.353 version binary already present in `~/.local/share/claude/versions/` was launched directly in the remote tmux test session (without modifying the user symlink). With plugin 0.4.1 user-scope installed by `:S2TRemoteInstall`, remote helper `list` reported the pane as `connected` with verified tmux location.
- Two remote detached Claude panes (`%0` fill/control, `%1` submit) were used with local Neovim as sender: live-mic acoustic `hello` → real Doubao ASR `Hello.` → local Neovim confirm border `待确认 | Nuc · s2t-live-remote-7c · cd · %0 …`; pre-confirm dispatch 0; SSH helper ready/verify → remote hub `/request` → remote plugin/Claude TUI. Fill receipt `dd80298c…` filled, draft `Hello.`, 0→0 target user messages; submit receipt `df5d9e47…` submitted, target transcript 0→1 user message `Hello.`, remote control pane `%0` draft/test transcript unchanged (0→0). Evidence: `evidence/ssh-nuc-claude-go-{fill,submit}-live-mic.json`.
- Remote host has no Pi/OMP CLIs, so remote Pi/OMP rounds remain BLOCKED.

### 4.3 Microphone live-mic evidence
- Real microphone capture works on the local Mac (default input device SRS-XB100 Bluetooth microphone; SoX recording succeeded with permission). Playing a TTS `hello` cue through the built-in MacBook speakers (explicit CoreAudio output device) into the real default microphone produced real ASR `Hello.`/`hello`; the same live `tmux_voice.py --mode live` path was used for local and SSH Claude fill/submit rounds above. This is labelled `LIVE-MIC` with an explicit acoustic TTS cue note: the microphone/recording/ASR path is real and no isolated recorder was used, but the sound source was synthesized TTS rather than a human voice; a human-voice round remains recommended for final production sign-off.

## 5. Adversarial review (red-team) findings and fixes

Scope reviewed: full diff `0e13bd6..HEAD`, all tests, R1–R9 and KTD1–KTD5. Focus areas: identity verification, authorization revocation, concurrency/timing boundaries, credential isolation, rollback paths. Regression tests were added so tests can detect cross-send, dropped delivery, duplicate delivery, and missing evidence rather than only happy paths.

| # | Finding / reproduction | Impact | Root cause | Fix commit | Regression test & revalidation |
|---|---|---|---|---|---|
| 1 | Launching a real Claude Code tmux session registered no hub session; `/register` returned 403 (observed via Claude `--debug` log: register 403 in 265ms). | Real tmux Claude targets stopped as `not_in_cmux`; offline plugin harness passed because it ran in Node with `process.env`. | Claude function-hook worker runtime has **no Node globals** (`typeof process === "undefined"`); tmux locators were read via `process.env`. | `0298ae9` | Read `TMUX`/`TMUX_PANE` via host `$.env.get` at `session.start` call site (static validator-compatible), kept Node fallback; registered `plugin_js.py::tmux_location_env_report`; plugin template bumped 0.4.1 so deployed copies refresh; live tmux Claude then registered with verified pane/tty/foreground location; plugin JS/hub contract/deploy revalidated. |
| 2 | Loading real user config resulted in empty `doubao`/`deepseek` defaults and missing API key despite valid `credentials.json`. | Real ASR/polish and potentially other map configs wiped; offline suites masked by minimal fixtures. | `deep_merge` list-replacement heuristic (`vim.islist(value) or ...`) treated empty map override sections (e.g. `env_overrides().doubao = {}`) as lists, replacing defaults with `{}`. | `8478e69` | Only replace when both sides are lists; regression test asserts empty map override keeps `doubao.url`/`deepseek.base_url` while explicit `hosts = {}` still clears; real Credentials load and real ASR verified; target suite revalidated. |
| 3 | First real SSH invocation from a long temp/data directory failed `ssh_failed` with empty stderr; manual reproduction showed OpenSSH `ControlPath too long (>=104 bytes)`. | Every real SSH bootstrap/list/lifecycle failed on hosts with normal-length user data paths. | ControlPath built under full `base_dir`/temp path plus `%r-%C`; OpenSSH Unix socket path limit ~104 bytes. | `f162a4d` | Use short `/tmp/s2t-ssh-<uid>-<homehash>/%C` with ownership/symlink verification; test asserts ControlPath length <100; real `ssh Nuc` bootstrap doctor then passed; ssh/lifecycle suites revalidated. |
| 4 | Real remote Nuc install would fail to locate Claude CLI in non-interactive SSH (`PATH` lacks `~/.local/bin`). | Remote plugin installation failed despite CLI present. | Remote installer inherited SSH PATH only; `claude` lived in `~/.local/bin`. | `ea7eeb0` | Lifecycle falls back to `$HOME/.local/bin/claude` when `S2T_CLAUDE_CLI` unset and PATH lookup fails; real Nuc install/update/uninstall succeeded; lifecycle tests revalidated. |
| 5 | Post-body dispatch timeout did not cancel the SSH transport child until its fallback timer. | Timed-out helper/ssh subprocess could linger for ~750ms+; cleanup contract weaker than required. | Dispatch timer called `mark_unknown` without invoking `transport.cancel` on the post-body path. | `f162a4d` | Invoke `transport.cancel` before marking unknown on timeout; SSH test now asserts pid files drain promptly after delayed-receipt timeout; dispatch unit tests and ssh integration revalidated. |
| 6 | Untracked `deep_merge`/`$.env`/ControlPath issues would have been missed by mocked tests; rule check confirms SSH text never appears in argv/logs, frame caps enforced both directions, non-owned remote dirs/arch/tamper/pre-body faults leave old state/zero writes, and unknown locks keyed by complete target identity including host/pane/session/agent/generation. | Evidence integrity: tests assert zero body writes for all pre-ready faults, exact-once delivered counts for lost/delayed/mismatched receipts, cross-pane/agent/generation rejects, and separate control transcripts. | Review of R1–R9/KTD1–KTD5 against all added tests; no further exploitable issue found after fixes 1–5. | — | Re-ran full offline suite, Go tests, deploy + verify, both hub contracts, ssh/lifecycle simulator and real Nuc lifecycle after fixes. |

Review checklist disposition:
- **R1/R2/R6**: per-tab complete-identity bindings; picker/confirm/test cover same pane id on different hosts and stable keys; background/detached allowed for tmux; preview uses non-focusing hint only; old config/local behavior unchanged.
- **R3/R4**: tmux enumerates all windows, dedupes linked windows and nested sessions (tmux preferred, outer cmux suppressed); receiver-only delivery across Claude/Pi/OMP; no send-keys/clipboard fallback; Python explicitly refuses Pi/OMP.
- **R5/R8**: draft/busy/identity/capability rejections definite with body retained; unknown receipt/timeout/disconnect locks the complete target; late/mismatched receipts rejected; close/clear revoke unsubmitted authorization; host failures isolated per host.
- **R7/R9**: explicit host alias validation, BatchMode/strict host key/no PTY/isolated ControlPath args, bounded frames, manifest checksums, private temp staging, non-owned refusal, architecture check, version health check, rollback, read-only doctor, owned-only uninstall preserving shared state/credentials; replay/live harness plus real ASR/transcript evidence.
- **KTD1–KTD5**: provider/transport/dispatch ownership, in-host process+tty+foreground+ancestry+server-generation verification, v2 capability negotiation (`tmux_v1`, explicit upgrade block), in-host helper calling loopback hub with on-demand detached start, pre-body ready/authorization boundary and post-body unknown semantics. Long-term secrets and prompt text never appear in argv/logs/error echoes.

## 6. Remaining blockers and Definition of Done status

**Definition of Done is NOT fully satisfied** because the Verification Contract requires V1–V11 all green with real live evidence for every listed combination/round and no BLOCKED items. The following remain blocked/unexecuted (not counted as PASS):

1. **Human-voice vs acoustic TTS cue**: local tmux and real SSH Claude Go-hub fill/submit double rounds were completed with real microphone capture of an acoustic TTS `hello` cue (built-in speaker → real default microphone). A human-voice live round was not possible from automation; if the maintainer requires strictly human utterance, re-run `tests/e2e/tmux_voice.py --mode live` without `--cue-audio`.
2. **V1 remaining groups**: Claude live double rounds for Python Hub on cmux/local tmux/SSH tmux and Go Hub on cmux were not executed (cmux live workspace/control matrix not set up). Local/SSH Go-hub tmux Claude live fill/submit completed; Python hub tmux contracts pass offline.
3. **Pi/OMP live matrix (V2)**: Pi CLI absent locally and on Nuc; local OMP 19.8.2 and remote Pi/OMP live TUI voice rounds for cmux/local tmux/SSH tmux not run. Offline Go real-tmux Pi/OMP contract and extension guard tests pass.
4. **cmux live matrix (V4 and cmux parts of V1–V3/V6/V7)**: cmux provider old behavior and nested dedupe covered offline; fresh cmux live Python/Go Claude and Pi/OMP double rounds, cmux-embedded tmux `%3` live focus checks not executed.
5. **V3**: PASS (local/SSH detached + other-window attached live fill/submit); no remaining V3 blocker.
6. **V8 remaining**: only one Linux SSH host (`Nuc`) is available; two-real-host live same-pane routing and offline-host + online-host live picker run remain unexecuted. V9 PASS via per-plan simulated test proxy; V10 PASS via real `Nuc` rollback/uninstall plus control-host/local checks.
7. **Remaining live matrices (V5–V7)**: two-tab/temporary-Tab/Clear, draft/busy rejection, and exit/pane/server/session replacement voice rounds for every client remain unexecuted beyond the real-tmux contracts, offline NUI tests, and local control-draft observation.
8. **Default remote CLI version**: Nuc default `claude` symlink is 2.1.347 (function hooks not loaded); live SSH rounds used the existing 2.1.353 version binary directly. Remote users need Claude Code ≥2.1.348 for tmux target registration.

Cleanup performed for this run: local live Claude tmux test server/sessions stopped and temporary WAVs/driver scripts removed; Nuc test tmux session/server stopped, remote Claude `.claude.json` restored from backup, remote test `/tmp` directory/debug log/backup removed, remote installation uninstalled with state/credentials preserved (no remote helper/bin left); only sanitized evidence and docs are added to the repository.

## 6.1 Remediation attempts for blocked items

- **Pi CLI**: temporarily installed `@mariozechner/pi-coding-agent@0.73.1` from npm into an isolated prefix and launched the real Pi TUI in an isolated tmux/config (`PI_CODING_AGENT_DIR`, `--no-session`). The process started but produced no rendered TUI output and did not register with the Go hub; existing `tests/e2e/agent_extensions.py` timed out waiting for Pi registration. Temporary prefix/logs/tmux server were removed; no pass was claimed.
- **cmux**: 进一步调试确认 cmux app 的 Unix socket 实际可连接（`~/Library/Application Support/cmux/cmux.sock`，app pid 存在），原始协议读回 `ERROR: Access denied — only processes started inside cmux can connect`；本执行会话未运行在 cmux 终端内（无 `CMUX_SURFACE_ID` 等），`cmux ping/tree/identify` 因此均报 `Failed to write to socket`。未重启用户正在运行的 cmux app，也未改变其桌面会话；因此无法在本会话创建 cmux 隔离工作区/真机矩阵。
- **Second SSH host**: `orb` is an OrbStack container reached at `127.0.0.1`; the plan explicitly forbids localhost as a substitute for real cross-host acceptance ("真实跨机用例必须跨主机，localhost 仅作预检"), so only `Nuc` qualifies as a real SSH host. `orb` also lacks claude/omp/pi clients.
- **Remote default Claude**: Nuc's `~/.local/bin/claude` symlink points to 2.1.347, which showed no function-hook module loading; live SSH rounds used the existing 2.1.353 binary in `~/.local/share/claude/versions/` directly without altering the user symlink.
- **Human voice**: automation cannot produce human speech; live microphone rounds used an acoustic TTS `hello` cue through built-in speakers captured by the real default microphone (labelled explicitly, not isolated recorder). A human-voice re-run remains a manual step.

## 7. Reproduction commands

```sh
# Offline and Go gates
nvim --headless -u tests/minimal_init.lua -l tests/run.lua
(cd receiver && go test ./...)
./scripts/build-receiver-hub.sh
./scripts/install-receiver-plugins.sh
./scripts/install-receiver-plugins.sh --verify-only

# Hub contracts / deploy / helper tests
python3 tests/integration/hub_contract.py --backend python
python3 tests/integration/hub_contract.py --backend go
python3 tests/integration/plugin_deploy.py
python3 tests/integration/remote_helper.py
bun tests/integration/agent_extensions.ts

# Live/replay voice round (requires live target session, real credentials)
python3 tests/e2e/tmux_voice.py --mode replay --action fill \
  --session-id <claude-session-id> --tmux-socket <local-socket> \
  --audio-file /tmp/s2t-hello.wav --control-session-id <control-session-id>
python3 tests/e2e/tmux_voice.py --mode live --action submit \
  --session-id <claude-session-id> --tmux-socket <local-socket> \
  --control-session-id <control-session-id>
```

## 8. Finalization note

U7 delivery commits: `4b46eb21d727b00b083eef97e0ad18d2d72e9bcf` and live evidence/follow-up `39ee32a88004af34e5e5061efe8a57de635389cc` (plus this finalization report update). All unit/fix/U7 commits listed in §1 are verified
on `origin/main`. Full offline suite, Go tests and deployment verification were
re-run green after the fixes; V1–V11 live matrix remains partially BLOCKED as
listed in §6 and Definition of Done is not claimed complete. Merge and release
remain for the maintainer.
