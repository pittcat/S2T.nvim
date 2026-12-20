# S2T.nvim cmux Agent Voice Input — Live E2E Protocol

This document defines the live voice acceptance protocol for the cmux agent
voice-input feature. The multi-agent hub round separately verifies Pi 0.73.1
and OMP 19.7.0 fill/submit through real TUIs and Neovim dispatch; live voice
recording/ASR evidence for those clients must still be recorded when claimed
as a live voice round, otherwise mark the voice segments not executed.

## Current availability gate

Before any live delivery step, check `docs/cmux-compatibility.md`.

- **Claude Code 2.1.348** now has a verified safe in-session receiver: the
  official plugin function hooks module (`--plugin-dir` rendered from
  `lua/s2t/output/claude_plugin/`) plus the local loopback hub
  (`lua/s2t/output/claude_receiver_hub.py setup/serve`). It binds the live
  PID/session/`CMUX_SURFACE_ID`, rejects busy/approval and non-empty drafts,
  verifies fill-only equality, returns matched receipts, and rejects exited or
  replaced sessions. Live V1–V10 can be executed; see
  `docs/acceptance/20261217-011917/report.md`.
- **Codex CLI**: **support is dropped** (not a supported delivery target).
  Evidence records no safe session receiver (no composer draft/fill/guard API;
  shared app-server `turn/start` and `thread/queue/add` start a new turn while
  an existing draft remains; `codex queue --message` puts text in argv and has
  no matched completion receipt; same-PID thread switch can deliver to a
  hidden old thread). Codex may only be recorded through negative/diagnostic
  cases; send-only mode is not planned. Evidence: `tests/e2e/codex.md`.
- **Pi 0.73.1 / OMP 19.7.0** are verified through the Go hub's
  `multi_agent_v1` channel and user-scope extensions (`:S2TPiInstall` /
  `:S2TOmpInstall`). Offline: `tests/integration/agent_extensions.ts` and
  `tests/integration/agent_extensions.lua`; real TUI fill/submit/draft/busy/
  uninstall evidence via `python3 tests/e2e/agent_extensions.py --pi-cli ...
  --omp-cli ...` (isolated dirs, synthetic markers only). These counts are
  reported separately from the V1–V10 voice matrix below.
- UI-only and offline protocol behavior can still be verified with the
  headless suite and the isolated receiver fixture; those results are recorded
  separately from live Agent delivery.

## Environment setup

1. Record exact versions: macOS, Neovim, cmux, Claude Code, Codex CLI, and the
   commit under test. Use one run ID (for example `20261217-001200`).
2. Inside a cmux terminal (socket access mode `cmuxOnly`), create a dedicated
   test workspace containing side-by-side surfaces for Neovim, Claude Code, and
   Codex. Create a second workspace with a duplicate-name test session, and a
   hidden workspace for visibility/non-target checks. Never use production
   sessions, real project prompts, or non-test workspaces as targets.
3. Record for every target: Surface UUID, Workspace UUID, live session/thread
   identity, title, initial focus, and baseline user-message count. Put the
   Agent sessions on an isolated `CODEX_HOME` and/or separate session IDs/names
   when testing; pass `--name`/`--session-id` for Claude tests.
4. Begin a local-only screen capture covering the cmux window with Neovim,
   target, and control surfaces. Capture paired with real logs/terminal output.
   Use only synthetic corpus such as “请只回复本会话的测试代号，后接数字四八二七，
   不调用工具” with a fresh random number per run.
5. Verify SoX, microphone permission, Doubao ASR, and DeepSeek availability in
   the target environment. Offline suites must not access any cloud service.
6. Cleanup after testing: stop test Agent sessions, close test surfaces and
   workspaces, remove temporary `CODEX_HOME`/test files, and restore the user's
   original focus/workspace. Delete temporary credentials copies if any.

## Automated commands

```sh
# Full offline unit + integration + headless E2E suite; nonzero on failure.
nvim --headless -u tests/minimal_init.lua -l tests/run.lua

# Optional read-only live cmux connectivity inside a dedicated cmux workspace.
S2T_CMUX_LIVE=1 nvim --headless -u tests/minimal_init.lua -l tests/e2e/cmux.lua

# cmux 2.x app-control RPC probe (private fake socket; no live target).
python3 tests/e2e/cmux_wire.py

# Real Pi/OMP extension fill/submit/draft rejection/uninstall (isolated dirs).
python3 tests/e2e/agent_extensions.py --pi-cli /path/to/pi --omp-cli omp

# Full voice pipeline (synthetic TTS WAV -> real Doubao ASR -> real Neovim TUI
# confirm popup -> Ctrl-S fill / Enter submit -> real Pi/OMP TUI + receipt;
# isolated cmux target/control workspace; physical microphone not used).
python3 tests/e2e/voice_agents.py --agents omp pi \
  --pi-cli /path/to/pi --omp-cli /usr/local/bin/omp --actions fill submit
```

The default offline suite never talks to a real cmux socket or cloud API. The
live voice run below is manual/semi-manual and requires human review of
recording frames and Agent transcripts.

## Live voice rounds

Run separate rounds for each supported client (Claude Code, Pi, OMP); Codex is
unsupported and may only be recorded through negative/diagnostic cases. In a
round use the selected client as target and another client as control, then
swap/check the control. The multi-agent real evidence in
`docs/acceptance/multi-agent-receiver.md` covers Pi/OMP TUI fill/submit/draft
rejection/uninstall and Neovim dispatch; it does not claim real microphone/ASR
voice recording unless separately recorded here.
Each round uses a fresh random number and a per-session test code.

1. In Neovim inside the dedicated workspace, run `:S2TRecord` to start and stop
   real recording. Speak the fixed synthetic sentence for this run. Record the
   raw ASR text and final confirmation text. If the number is misrecognized,
   record the ASR deviation and re-record once without editing; manual editing
   is a separate edit case.
2. Confirm the popup border target label (workspace · terminal name · short id)
   matches the actual flashing region. Wait at least three seconds: verify the
   target session has no new input/user message. Press Enter once.
3. Compare the target session's single new user message with the final text.
   Verify the subsequent assistant message contains the correct test code and
   digits. Input echo, command exit code, or an old reply do not count.
4. Observe for five seconds after the reply completes: the control session's
   message count and draft are unchanged, the source Neovim buffer is unchanged,
   and cmux/OS focus remains on Neovim. If no valid reply arrives within two
   minutes, classify as delivery/model/external-service issue and do not retry
   automatically.
5. For negative cases use only harmless test markers. Prefer a pausable
   simulated receiver for exit races; real Shell scenarios only verify the
   rejection path.

## Live acceptance matrix (run separately for supported clients)

| ID | Preconditions / action | Pass condition | Evidence |
|---|---|---|---|
| V1 | Execute the complete voice flow against a live target | Target has one new matching user message followed by correct reply | Screen capture, transcript role/turn delta, run ID |
| V2 | Both targets visible; open confirm, Tab switch, f re-flash, cancel | Frames show matching region lit then restored; non-target does not flash; zero delivery; focus/workspace unchanged | Timestamped frames, focus events |
| V3 | Select hidden target, then simulate flash failure | Workspace and hidden/failure reason explicitly shown; no automatic focus/workspace jump or false success | Popup screenshot, focus trace |
| V4 | Bind two tabs to different sessions; transcribe, switch tabs, return, temporarily change target, polish, submit | AE1 forwarding/no-forwarding both ways; next session still uses original binding | Tab labels, target/control message delta |
| V5 | Send Chinese, blank lines, code block, literal backslash, long text with Ctrl-S | Matches AE3 byte-for-byte; no new conversation turn; repeat submit refuses to overwrite draft | Draft snapshot, zero turn delta |
| V6 | Clear test draft; send multiline text with two rapid Enter presses | Only one complete user message, no split; success re-flashes only target | Message body, action counter, recording |
| V7 | Preview then close target, exit to Shell, or launch same-name new session in place | AE2: invalid target, new/Shell input empty, original text copyable | Identity before/after, input observation |
| V8 | Try both actions with existing draft, busy state, and approval prompt | Original draft/authorization unaffected; text retained | Before/after screenshots, rejection events |
| V9 | Disconnect test transport before delivery, then simulate lost receipt after write | First: zero write; second: result unknown and no retry | Request and receiver event table |
| V10 | Clear binding or disable integration; repeat local paste, copy, cancel, and selection polish | Identical to pre-change local behavior; zero remote calls | Buffer diff, invocation counters |

## Verdict and evidence rules

Each record includes run ID, case, client version, target/control anonymous
identifiers, method, expected, actual, evidence location, verdict, reviewer,
and timestamp. Allowed verdicts: **通过 / 失败 / 阻塞 / 未执行**. Missing
evidence is never a pass. Wrong target, duplicate delivery, unconfirmed write,
draft loss, or stolen focus is an immediate failure. Keep raw recordings and
audio local; attach only desensitized excerpts. Mark externally blocked cases
separately and do not fold them into a pass rate.

See `tests/e2e/report-template.md` for the record format,
`docs/acceptance/20261217-011917/report.md` for the latest run (Claude live
V1–V10 passed; Codex blocked in that round), and `docs/acceptance/20261216-225749/report.md`
for the earlier U1/UI/offline run.
