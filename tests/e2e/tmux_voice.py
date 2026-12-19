#!/usr/bin/env python3
"""Live/replay voice acceptance harness for local and SSH tmux targets (U7).

Each round:
  1. binds an existing live Claude tmux session discovered through the real
     target picker/provider (local tmux or configured SSH host),
  2. drives the real Neovim recording command, real Doubao ASR, and the real
     confirmation popup (new history record + new popup synchronized per round),
  3. performs Ctrl-S fill or Enter submit (double Enter to check duplicate
     suppression), and
  4. verifies the matched Receiver receipt plus independent user-message
     deltas from the Claude session transcript (and optional control session).

`--mode replay` feeds an isolated TTS WAV through the custom recorder; it is
explicitly a replay, not a live microphone capture. `--mode live` uses the
default SoX microphone recorder and requires a person to say "hello".
"""
from __future__ import annotations

import argparse
import json
import os
import secrets
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def tmux_bin() -> str:
    for c in (os.environ.get("S2T_TMUX_BIN"), "/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"):
        if c and os.path.isfile(c) and os.access(c, os.X_OK):
            return c
    return "tmux"


def normalize_hello(text: str) -> str:
    return (text or "").strip().rstrip(".!?。！？").strip().lower()


def transcript_paths(session_id: str, ssh_host: str | None) -> list[str]:
    stem = f"~/.claude/projects/*/{session_id}.jsonl"
    if ssh_host:
        proc = subprocess.run(
            ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=6", ssh_host,
             f"ls -1 {stem} 2>/dev/null || true"],
            capture_output=True, text=True, timeout=15,
        )
        return [ln.strip() for ln in proc.stdout.splitlines() if ln.strip()]
    return [str(p) for p in Path.home().glob(f".claude/projects/*/{session_id}.jsonl")]


def read_transcript(session_id: str, ssh_host: str | None) -> list[dict]:
    messages = []
    for path in transcript_paths(session_id, ssh_host):
        if ssh_host:
            proc = subprocess.run(
                ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=6", ssh_host,
                 f"cat {shlex.quote(path)} 2>/dev/null || true"],
                capture_output=True, text=True, timeout=20,
            )
            raw = proc.stdout
        else:
            try:
                raw = Path(path).read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
        for line in raw.splitlines():
            if not line.strip():
                continue
            try:
                obj = json.loads(line)
            except Exception:
                continue
            if obj.get("type") != "user":
                continue
            msg = obj.get("message") or {}
            content = msg.get("content")
            is_tool = (isinstance(content, list) and content and isinstance(content[0], dict)
                       and content[0].get("type") == "tool_result")
            if msg.get("role") == "user" and not is_tool:
                messages.append({"content": content})
    return messages


def user_text(content) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for item in content:
            if isinstance(item, dict) and item.get("type") == "text":
                parts.append(str(item.get("text", "")))
        return "\n".join(parts)
    return str(content or "")


LUA_DRIVER = r"""
local root = vim.env.S2T_TMUXVOICE_TMP
vim.fn.mkdir(root .. "/audio", "p")
vim.fn.mkdir(root .. "/logs", "p")
for _, p in ipairs({ vim.fn.expand("~/.vim/plugged/nui.nvim"), vim.fn.expand("~/.local/share/nvim/lazy/nui.nvim") }) do
  if vim.fn.isdirectory(p) == 1 then
    vim.opt.runtimepath:prepend(p)
    package.path = p .. "/lua/?.lua;" .. p .. "/lua/?/init.lua;" .. package.path
    break
  end
end
local target_session = vim.env.S2T_TMUXVOICE_SESSION or ""
local ssh_host = vim.env.S2T_TMUXVOICE_SSH or "" or ""
local tmux_socket = vim.env.S2T_TMUXVOICE_SOCKET or ""
local action = vim.env.S2T_TMUXVOICE_ACTION or ""
local replay_wav = vim.env.S2T_TMUXVOICE_REPLAY_WAV or ""
local cue_audio = vim.env.S2T_TMUXVOICE_CUE_AUDIO or ""
local cue_device = vim.env.S2T_TMUXVOICE_CUE_DEVICE or "MacBook Pro扬声器" or ""
local live_seconds = tonumber(vim.env.S2T_TMUXVOICE_LIVE_SECONDS or "3")
local confirm_wait = tonumber(vim.env.S2T_TMUXVOICE_CONFIRM_WAIT or "3")
local state_file = vim.fn.expand("~/.local/share/nvim/s2t/claude-receiver.json")
local creds_file = vim.fn.expand("~/.local/share/nvim/s2t/credentials.json")
local audio_cfg = { save_audio_files = false }
if replay_wav ~= "" then
  audio_cfg.record_command = { "sh", "-c", "cp -- " .. vim.fn.shellescape(replay_wav) .. " \"$1\"; sleep 30", "sh", "%output%" }
end
local hosts = {}
local local_enabled = true
if ssh_host ~= "" then
  hosts = { { ssh = ssh_host, alias = ssh_host, dispatch_timeout_ms = 20000 } }
  local_enabled = false
else
  tmux_socket = tmux_socket ~= "" and tmux_socket or nil
end
require("s2t.config").setup({
  paths = {
    base_dir = root, config_file = root .. "/config.json", credentials_file = creds_file,
    history_file = root .. "/history.json", prompts_file = root .. "/prompts.json",
    audio_dir = root .. "/audio", logs_dir = root .. "/logs", log_file = root .. "/logs/s2t.log",
  },
  output = {
    cmux = { enabled = false, dispatch_timeout_ms = 5000, claude_receiver = {
      state_file = state_file, auto_start = true, backend = "go",
    } },
    tmux = { enabled = true, local_enabled = local_enabled, socket = tmux_socket,
      dispatch_timeout_ms = 20000, hosts = hosts },
  },
  debug = { flag_file = root .. "/debug.flag", trace_flag_file = root .. "/trace.flag" },
  system_notify = { enabled = false },
  deepseek = { enabled = false },
  audio = audio_cfg,
})
local function emit(label, tbl)
  print(label .. " " .. vim.json.encode(tbl))
end
require("s2t.commands").register()
require("s2t.init").setup_autocmds()
local target = require("s2t.core.target")
local dispatch = require("s2t.output.dispatch")
local confirm = require("s2t.ui.nui.confirm")
local history = require("s2t.store.history")
local baseline_history = {}
for _, item in ipairs(history.list()) do baseline_history[item.id] = true end
local confirm_open_count = 0
local opened = nil
local orig_open = confirm.open
confirm.open = function(opts)
  confirm_open_count = confirm_open_count + 1
  local h = orig_open(opts)
  opened = { handle = h, opts = opts, seq = confirm_open_count }
  return h
end
local results = {}
local orig_req = dispatch.request
dispatch.request = function(opts, cb)
  return orig_req(opts, function(res)
    table.insert(results, res)
    if cb then cb(res) end
  end)
end
local baseline_confirm = confirm_open_count
local list_done, list_res = false, nil
target.list_candidates({ force = true }, function(res) list_res = res; list_done = true end)
assert(vim.wait(25000, function() return list_done end, 50), "target list timeout")
assert(list_res and list_res.ok, "target list failed: " .. vim.json.encode(list_res or {})
  .. " providers=" .. vim.json.encode(target.providers())
  .. " cfg=" .. vim.json.encode(require("s2t.config").get().output.tmux))
local source_expected = ssh_host ~= "" and "ssh" or "tmux"
local chosen = nil
for _, c in ipairs(list_res.candidates or {}) do
  if c.session_id == target_session and c.source == source_expected
    and (ssh_host == "" or c.host == ssh_host) then
    chosen = c
    break
  end
end
assert(chosen, "target session not found in live candidates")
assert(chosen.receiver_status == "connected", "target receiver not connected: " .. tostring(chosen.receiver_status))
local bound = assert(target.bind(vim.api.nvim_get_current_tabpage(), chosen))
emit("BOUND", { label = bound.label, host = bound.host_label or bound.host or "本机",
  source = bound.source, pane = bound.location and bound.location.pane_id,
  session_id = bound.session_id, visible = bound.visible, agent = bound.agent })
vim.cmd("S2TRecord")
if replay_wav ~= "" then
  vim.wait(400, function() return false end, 20)
else
  if cue_audio ~= "" then
    vim.defer_fn(function()
      vim.fn.jobstart({ "sox", "-q", cue_audio, "-t", "coreaudio", cue_device })
    end, 600)
  end
  vim.wait(live_seconds * 1000, function() return false end, 50)
end
vim.cmd("S2TRecord")
assert(vim.wait(30000, function() return confirm_open_count > baseline_confirm end, 50),
  "new confirmation popup did not open")
local h = opened.handle
assert(h and h.get_state and h.get_state() == "pending", "confirmation not pending")
local final_text = h.get_buf_text()
local border = h.get_border_text()
local new_history = nil
for _, item in ipairs(history.list()) do
  if not baseline_history[item.id] then new_history = item end
end
assert(new_history ~= nil, "no new history record for this round")
assert(new_history.text == final_text, "history text differs from confirm popup")
local pre_dispatch = #results
vim.wait(confirm_wait * 1000, function() return false end, 50)
local pre_dispatch_after_wait = #results
vim.api.nvim_set_current_win(h.winid)
if action == "fill" then
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-s>", true, false, true), "x", false)
else
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR><CR>", true, false, true), "x", false)
end
assert(vim.wait(12000, function() return #results > pre_dispatch_after_wait end, 50), "dispatch result timeout")
local res = results[#results]
local post_state = h.get_state and h.get_state() or "closed"
emit("RESULT_JSON", {
  text = final_text, history_id = new_history.id,
  border = border, action = action,
  pre_confirm_dispatch = pre_dispatch_after_wait,
  post_state = post_state,
  receipt = { ok = res.ok, status = res.status, code = res.code, definite = res.definite,
    request_id = res.request_id, action = res.action },
})
vim.wait(300, function() return false end, 20)
"""


def run_round(args) -> dict:
    tmp = Path(tempfile.mkdtemp(prefix="s2t-tmux-voice-"))
    os.chmod(tmp, 0o700)
    try:
        driver = tmp / "driver.lua"
        driver.write_text(LUA_DRIVER, encoding="utf-8")
        env = dict(os.environ)
        env.update({
            "S2T_TMUXVOICE_TMP": str(tmp),
            "S2T_TMUXVOICE_SESSION": args.session_id,
            "S2T_TMUXVOICE_SSH": args.ssh_host or "",
            "S2T_TMUXVOICE_SOCKET": args.tmux_socket or "",
            "S2T_TMUXVOICE_ACTION": args.action,
            "S2T_TMUXVOICE_CONFIRM_WAIT": str(args.confirm_wait),
            "S2T_TMUXVOICE_LIVE_SECONDS": str(args.live_seconds),
            "S2T_TMUXVOICE_REPLAY_WAV": "",
            "S2T_TMUXVOICE_CUE_AUDIO": str(args.cue_audio) if (args.mode == "live" and args.cue_audio) else "",
            "S2T_TMUXVOICE_CUE_DEVICE": args.cue_device,
        })
        for key in ("S2T_CONFIG_TEST_ISOLATED", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT"):
            env.pop(key, None)
        if args.mode == "replay":
            if not args.audio_file or not Path(args.audio_file).is_file():
                raise SystemExit("replay mode requires --audio-file WAV")
            env["S2T_TMUXVOICE_REPLAY_WAV"] = str(Path(args.audio_file).resolve())
        target_before = read_transcript(args.session_id, args.ssh_host)
        control_before = (read_transcript(args.control_session_id, args.ssh_host)
                          if args.control_session_id else None)
        nvim_cmd = [args.neovim, "--headless", "-u", "tests/minimal_init.lua",
                    "-c", f"luafile {driver}", "-c", "qa!"]
        proc = subprocess.run(nvim_cmd, cwd=str(ROOT), env=env, capture_output=True,
                              text=True, timeout=args.timeout)
        out = proc.stdout or ""
        bound = None
        summary = None
        for line in out.splitlines():
            if line.startswith("BOUND "):
                bound = json.loads(line[len("BOUND "):])
            elif line.startswith("RESULT_JSON "):
                summary = json.loads(line[len("RESULT_JSON "):])
        if summary is None:
            raise AssertionError(f"driver failed rc={proc.returncode}\nSTDOUT:\n{out[-2000:]}\nSTDERR:\n{(proc.stderr or '')[-2000:]}")
        time.sleep(args.settle)
        target_after = read_transcript(args.session_id, args.ssh_host)
        control_after = (read_transcript(args.control_session_id, args.ssh_host)
                         if args.control_session_id else None)
        final_text = summary["text"]
        if normalize_hello(final_text) != "hello":
            raise AssertionError(f"ASR hello validation failed: {final_text!r}")
        target_delta = len(target_after) - len(target_before)
        result = {
            "mode": args.mode, "action": args.action, "ssh_host": args.ssh_host,
            "audio_source": ("live microphone (acoustic TTS cue)" if (args.mode == "live" and args.cue_audio)
                             else ("live microphone" if args.mode == "live" else "isolated recorder replay")),
            "session_id": args.session_id, "final_text": final_text,
            "bound": bound, "border": summary["border"],
            "pre_confirm_dispatch": summary["pre_confirm_dispatch"],
            "history_id": summary["history_id"],
            "receipt": summary["receipt"],
            "target_user_msgs_before": len(target_before),
            "target_user_msgs_after": len(target_after),
            "target_user_delta": target_delta,
            "control_user_delta": (len(control_after) - len(control_before)
                                   if control_after is not None else None),
        }
        if args.action == "fill":
            assert summary["pre_confirm_dispatch"] == 0, "delivery before confirmation"
            assert target_delta == 0, f"fill added {target_delta} user messages"
            assert result["receipt"]["ok"] is True and result["receipt"]["status"] == "filled", result["receipt"]
        else:
            assert target_delta == 1, f"submit user delta expected 1, got {target_delta}"
            new_content = user_text(target_after[-1]["content"])
            assert new_content == final_text, f"submitted user content {new_content!r} != {final_text!r}"
            assert result["receipt"]["ok"] is True and result["receipt"]["status"] == "submitted", result["receipt"]
        if args.control_session_id:
            assert result["control_user_delta"] == 0, "control session user messages changed"
        return result
    finally:
        import shutil
        shutil.rmtree(tmp, ignore_errors=True)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--mode", choices=["replay", "live"], required=True)
    parser.add_argument("--action", choices=["fill", "submit"], required=True)
    parser.add_argument("--session-id", required=True, help="live target Claude session id")
    parser.add_argument("--control-session-id", default=None)
    parser.add_argument("--ssh-host", default=None)
    parser.add_argument("--tmux-socket", default=None)
    parser.add_argument("--audio-file", default=None)
    parser.add_argument("--cue-audio", default=None,
                        help="optional AIFF played through speakers into the real microphone during live mode")
    parser.add_argument("--cue-device", default=os.environ.get("S2T_VOICE_CUE_DEVICE", "MacBook Pro扬声器"))
    parser.add_argument("--live-seconds", type=float, default=3.0)
    parser.add_argument("--confirm-wait", type=float, default=3.0)
    parser.add_argument("--settle", type=float, default=1.5)
    parser.add_argument("--timeout", type=int, default=120)
    parser.add_argument("--neovim", default=os.environ.get("S2T_E2E_NVIM") or shutil.which("nvim") or "nvim")
    parser.add_argument("--evidence-json", default=None)
    args = parser.parse_args(argv)
    try:
        result = run_round(args)
    except Exception as exc:
        print(f"FAIL tmux voice: {exc}", file=sys.stderr)
        return 1
    if args.evidence_json:
        Path(args.evidence_json).write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print("PASS tmux voice: " + json.dumps({
        k: result[k] for k in ("mode", "action", "ssh_host", "final_text", "receipt",
                               "target_user_delta", "control_user_delta", "pre_confirm_dispatch")
    }, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
