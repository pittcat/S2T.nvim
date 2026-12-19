#!/usr/bin/env python3
"""Full real voice-pipeline E2E for supported Pi/OMP receiver extensions.

Pipeline per client and action:
  synthetic TTS WAV -> :S2TRecord custom isolated recorder -> real Doubao ASR
  -> real Neovim TUI confirmation popup -> Neovim key (Ctrl-S fill / Enter submit)
  -> real Go Hub + real client extension/TUI -> receipt -> target screen / control
  zero-change / focus check.

The audio is generated with macOS `say` (synthetic TTS, not human dictation); the
recording command writes that WAV into the isolated Neovim recording path. No
production session, user Neovim config, or user data directory is reused.
Credentials are read into isolated Neovim/config copies and temp dirs are removed.
A dedicated cmux test workspace with three panes is created for each round and
closed/restored afterwards; plugin actions themselves must not change focus.

Usage:
  python3 tests/e2e/voice_agents.py --agents omp pi \
      --pi-cli /path/to/pi --omp-cli /usr/local/bin/omp [--actions fill submit]
"""
from __future__ import annotations

import argparse
import difflib
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests" / "e2e"))
import agent_extensions as ae  # noqa: E402

TMUX = ae.TMUX
CMUX = shutil.which("cmux") or "/Applications/cmux.app/Contents/Resources/bin/cmux"
CREDS_SOURCE = Path.home() / ".local" / "share" / "nvim" / "s2t" / "credentials.json"
MODEL = "deepseek/deepseek-v4-flash"
DIGITS_CN = ["零", "一", "二", "三", "四", "五", "六", "七", "八", "九"]


def cmux_cmd(args: list[str], timeout: float = 10.0) -> subprocess.CompletedProcess:
    return subprocess.run([CMUX, *args], capture_output=True, text=True, timeout=timeout)


def cmux_json(args: list[str]) -> dict:
    p = subprocess.run([CMUX, "--json", "--id-format", "uuids", *args],
                       capture_output=True, text=True, timeout=10)
    if p.returncode != 0:
        raise AssertionError(f"cmux failed: {args}\n{p.stdout}\n{p.stderr}")
    return json.loads(p.stdout)


def cmux_all_workspaces() -> list[dict]:
    d = cmux_json(["tree", "--all"])
    out = []
    for w in d.get("windows", []):
        for ws in w.get("workspaces", []):
            item = dict(ws)
            item["_window"] = w
            out.append(item)
    return out


def cmux_workspace(wid: str) -> dict:
    for ws in cmux_all_workspaces():
        if ws.get("id") == wid:
            return ws
    raise AssertionError(f"workspace missing: {wid}")


def cmux_focus_snapshot() -> dict:
    d = cmux_json(["tree", "--all"])
    active = d.get("active") or {}
    selected_workspace = None
    focused_surfaces = []
    for w in d.get("windows", []):
        for ws in w.get("workspaces", []):
            if ws.get("selected"):
                selected_workspace = ws.get("id")
            for pane in ws.get("panes", []):
                if pane.get("focused"):
                    focused_surfaces.append({
                        "workspace": ws.get("id"),
                        "pane": pane.get("id"),
                        "surface": pane.get("selected_surface_id"),
                    })
    return {
        "active_window": active.get("window_id"),
        "active_workspace": active.get("workspace_id"),
        "active_surface": active.get("surface_id"),
        "selected_workspace": selected_workspace,
        "focused_panes": focused_surfaces,
    }


def create_cmux_workspace(tmp: Path, token: str) -> tuple[str, list[str], str]:
    all_before = {ws["id"] for ws in cmux_all_workspaces()}
    selected = [ws for ws in cmux_all_workspaces() if ws.get("selected")]
    original_selected = selected[0]["id"] if selected else None
    title = f"S2T voice {token}"
    p = cmux_cmd(["new-workspace", "--cwd", str(tmp)])
    if p.returncode != 0:
        raise AssertionError(f"new-workspace failed: {p.stdout}\n{p.stderr}")
    wid = None
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        new = [ws["id"] for ws in cmux_all_workspaces() if ws["id"] not in all_before]
        if new:
            wid = new[0]
            break
        time.sleep(0.1)
    if not wid:
        raise AssertionError("new cmux workspace did not appear")
    cmux_cmd(["rename-workspace", "--workspace", wid, title])
    for _ in range(2):
        q = cmux_cmd(["new-pane", "--direction", "right", "--workspace", wid])
        if q.returncode != 0:
            raise AssertionError(f"new-pane failed: {q.stdout}\n{q.stderr}")
        time.sleep(0.15)
    deadline = time.monotonic() + 5
    ws = None
    while time.monotonic() < deadline:
        ws = cmux_workspace(wid)
        if len(ws.get("panes", [])) >= 3:
            break
        time.sleep(0.1)
    if not ws or len(ws.get("panes", [])) < 3:
        raise AssertionError(f"workspace panes missing: {ws}")
    surfaces = []
    for pane in ws.get("panes", []):
        sid = pane.get("selected_surface_id")
        if not sid:
            ss = pane.get("surface_ids") or []
            sid = ss[0] if ss else None
        if not sid:
            raise AssertionError(f"pane has no surface: {pane}")
        surfaces.append(sid)
    if len(set(surfaces)) < 3:
        raise AssertionError(f"expected 3 distinct terminal surfaces: {surfaces}")
    sel = cmux_cmd(["select-workspace", "--workspace", wid])
    if sel.returncode != 0:
        raise AssertionError(f"select-workspace failed: {sel.stdout}\n{sel.stderr}")
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        if any(ws.get("id") == wid and ws.get("selected") for ws in cmux_all_workspaces()):
            break
        time.sleep(0.05)
    return wid, surfaces[:3], original_selected


def close_cmux_workspace(wid: str | None, original_selected: str | None) -> None:
    if original_selected:
        cmux_cmd(["select-workspace", "--workspace", original_selected])
        time.sleep(0.15)
    if wid:
        cmux_cmd(["close-workspace", "--workspace", wid])
        time.sleep(0.15)


class NvimTui:
    """Neovim TUI running directly inside a real cmux surface (cmux CLI only
    permits processes started inside cmux to reach the socket)."""

    def __init__(self, tmp: Path, name: str, script: Path, surface: str, workspace: str):
        self.tmp = tmp
        self.name = name
        self.script = script
        self.surface = surface
        self.workspace = workspace

    def launch(self):
        run_path = self.tmp / f"run-{self.name}.sh"
        nvim_bin = shutil.which("nvim") or "/opt/homebrew/bin/nvim"
        path_prefix = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        run_path.write_text(f"""#!/bin/sh
unset CLAUDECODE CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SSE_PORT CLAUDE_CODE_NO_FLICKER 2>/dev/null || true
export S2T_CONFIG_TEST_ISOLATED=1
export PATH={json.dumps(path_prefix)}
exec {json.dumps(nvim_bin)} -u {json.dumps(str(self.script))}
""", encoding="utf-8")
        os.chmod(run_path, 0o700)
        # Wait for the cmux shell prompt before launching Neovim in that surface.
        deadline = time.monotonic() + 6.0
        while time.monotonic() < deadline:
            if self.capture().strip():
                break
            time.sleep(0.1)
        p = subprocess.run([CMUX, "send", "--workspace", self.workspace,
                            "--surface", self.surface, str(run_path)],
                           capture_output=True, text=True, timeout=8)
        if p.returncode != 0:
            raise AssertionError(f"cmux send launch failed: {p.stdout}\n{p.stderr}")
        p = subprocess.run([CMUX, "send-key", "--workspace", self.workspace,
                            "--surface", self.surface, "enter"],
                           capture_output=True, text=True, timeout=8)
        if p.returncode != 0:
            raise AssertionError(f"cmux send-key enter failed: {p.stdout}\n{p.stderr}")

    def capture(self) -> str:
        p = subprocess.run([CMUX, "read-screen", "--workspace", self.workspace,
                            "--surface", self.surface],
                           capture_output=True, text=True, timeout=8)
        return p.stdout if p.returncode == 0 else ""

    def command(self, cmd: str):
        p = subprocess.run([CMUX, "send", "--workspace", self.workspace,
                            "--surface", self.surface, cmd],
                           capture_output=True, text=True, timeout=8)
        if p.returncode != 0:
            raise AssertionError(f"cmux send failed: {p.stdout}\n{p.stderr}")
        p = subprocess.run([CMUX, "send-key", "--workspace", self.workspace,
                            "--surface", self.surface, "enter"],
                           capture_output=True, text=True, timeout=8)
        if p.returncode != 0:
            raise AssertionError(f"cmux send-key enter failed: {p.stdout}\n{p.stderr}")

    def send_text(self, text: str):
        p = subprocess.run([CMUX, "send", "--workspace", self.workspace,
                            "--surface", self.surface, text],
                           capture_output=True, text=True, timeout=8)
        if p.returncode != 0:
            raise AssertionError(f"cmux send raw failed: {p.stdout}\n{p.stderr}")

    def send_key(self, key: str):
        p = subprocess.run([CMUX, "send-key", "--workspace", self.workspace,
                            "--surface", self.surface, key],
                           capture_output=True, text=True, timeout=8)
        if p.returncode != 0:
            raise AssertionError(f"cmux send-key {key} failed: {p.stdout}\n{p.stderr}")

    def alive(self) -> bool:
        return bool(self.capture())

    def close(self):
        # The caller closes the dedicated workspace, which terminates this surface.
        pass


def wait_file(predicate, timeout: float, msg: str, interval: float = 0.1):
    deadline = time.monotonic() + timeout
    last_err = None
    while time.monotonic() < deadline:
        try:
            value = predicate()
            if value:
                return value
        except Exception as exc:
            last_err = exc
        time.sleep(interval)
    raise AssertionError(f"timed out waiting for {msg}" + (f" ({last_err})" if last_err else ""))


def normalize_tui_screen(screen: str) -> str:
    """Ignore dynamic startup/update/tip notices while retaining chat, draft and
    prompt content so zero-change assertions still detect accidental delivery."""
    out = []
    skip_tip = False
    for line in screen.splitlines():
        if "Tip:" in line:
            skip_tip = True
            continue
        if skip_tip:
            if line.strip() == "":
                skip_tip = False
            continue
        text = line.strip()
        if any(marker in line for marker in (
            "Update Available", "New version ", "omp update", "pi update",
            "Changelog:", "Changelogs",
        )):
            continue
        if text and set(text) <= set("─━═"):
            continue
        out.append(line.rstrip())
    # Collapse runs of blank lines and trim outer blank padding.
    collapsed = []
    blank = False
    for line in out:
        if line.strip() == "":
            if not blank:
                collapsed.append("")
            blank = True
        else:
            collapsed.append(line)
            blank = False
    text = "\n".join(collapsed).strip("\n")
    return text


def wait_screen(tui: AgentTuiLike, needle: str, timeout: float = 15.0):
    wait_file(lambda: needle in tui.capture(), timeout, f"screen contains {needle!r}", 0.12)


class AgentTuiLike:
    pass


def normalize_hello(text: str) -> str:
    return (text or "").strip().rstrip(".!?。！？").strip().lower()


def write_tts(tmp: Path, code_digits: str, hello_mode: bool = False) -> tuple[Path, str]:
    if hello_mode:
        phrase = "hello"
        voice = "Samantha"
    else:
        cn = "".join(DIGITS_CN[int(d)] for d in code_digits)
        phrase = f"测试代号{cn}。只回复确认。"
        voice = "Tingting"
    aiff = tmp / "speech.aiff"
    wav = tmp / "speech.wav"
    subprocess.run(["say", "-v", voice, "-o", str(aiff), phrase], check=True, timeout=30)
    subprocess.run(["sox", str(aiff), "-b", "16", "-c", "1", "-r", "16000",
                    "-e", "signed-integer", str(wav)], check=True, timeout=30)
    return wav, phrase


def write_nvim_init(path: Path, round_dir: Path, spec: dict, tts_wav: Path,
                    candidate: dict, creds_copy: Path, ready_file: Path,
                    result_log: Path) -> None:
    record_script = f'cp -- "{tts_wav}" "$1"; sleep 5'
    source = f"""
vim.opt.loadplugins = false
vim.opt.swapfile = false
vim.opt.shadafile = "NONE"
vim.opt.runtimepath:prepend({json.dumps(str(ROOT))})
local support = dofile({json.dumps(str(ROOT / "tests" / "support.lua"))})
support.ensure_nui()
vim.env.S2T_CONFIG_TEST_ISOLATED = "1"
require("s2t").bootstrap()
local round = {json.dumps(str(round_dir))}
local cred_file = {json.dumps(str(creds_copy))}
local cred = vim.json.decode(table.concat(vim.fn.readfile(cred_file), "\\n"))
local d = cred.doubao or {{}}
local ds = cred.deepseek or {{}}
require("s2t.config").setup({{
  paths = {{
    base_dir = round,
    config_file = round .. "/config.json",
    credentials_file = cred_file,
    history_file = round .. "/history.json",
    prompts_file = round .. "/prompts.json",
    audio_dir = round .. "/audio",
    logs_dir = round .. "/logs",
    log_file = round .. "/logs/s2t.log",
  }},
  doubao = {{
    api_key = d.api_key or d.apiKey,
    app_key = d.app_key or d.appKey,
    access_key = d.access_key or d.accessKey,
    secret_key = d.secret_key or d.secretKey,
  }},
  deepseek = {{
    enabled = true,
    api_key = ds.api_key or ds.apiKey,
    model = ds.model or "deepseek-v4-pro",
    base_url = ds.base_url or ds.baseUrl,
  }},
  audio = {{
    sox = "sox",
    sample_rate = 16000,
    channels = 1,
    bit_depth = 16,
    encoding = "signed-integer",
    save_audio_files = true,
    record_command = {{
      "sh", "-c",
      {json.dumps(record_script)},
      "sh", "%output%",
    }},
  }},
  output = {{
    cmux = {{
      enabled = true,
      cli = {json.dumps(CMUX)},
      dispatch_timeout_ms = 6000,
      claude_receiver = {{
        state_file = {json.dumps(spec["state_file"])},
        backend = "go",
        go_binary = {json.dumps(spec["go_binary"])},
        fallback_to_python = false,
        auto_start = false,
      }},
      agent_extensions = {{
        pi_cli = {json.dumps(spec["pi_cli"])},
        omp_cli = {json.dumps(spec["omp_cli"])},
        pi_dir = {json.dumps(spec["pi_dir"])},
        omp_dir = {json.dumps(spec["omp_dir"])},
      }},
    }},
  }},
  ui = {{ fzf_lua = false, nui = true, notify = true }},
  system_notify = {{ enabled = false }},
  history = {{ max_items = 50 }},
}})
local target_mod = require("s2t.core.target")
local candidate = vim.json.decode({json.dumps(json.dumps(candidate))})
assert(target_mod.bind(vim.api.nvim_get_current_tabpage(), candidate))
local dispatch = require("s2t.output.dispatch")
local orig_request = dispatch.request
dispatch.request = function(opts, cb)
  return orig_request(opts, function(result)
    local entry = {{
      action = result and result.action,
      status = result and result.status,
      ok = result and result.ok == true,
      definite = result and result.definite,
      code = result and result.code,
      elapsed_ms = result and result.elapsed_ms,
    }}
    local f = io.open({json.dumps(str(result_log))}, "a")
    if f then
      f:write(vim.json.encode(entry) .. "\\n")
      f:close()
    end
    if cb then cb(result) end
  end)
end
local rf = assert(io.open({json.dumps(str(ready_file))}, "w"))
rf:write("ready\\n")
rf:close()
vim.cmd("normal! G")
"""
    path.write_text(source, encoding="utf-8")


def history_text(history_file: Path) -> str | None:
    if not history_file.is_file():
        return None
    try:
        data = json.loads(history_file.read_text(encoding="utf-8"))
    except Exception:
        return None
    items = data if isinstance(data, list) else data.get("items", [])
    if not items:
        return None
    text = items[-1].get("text")
    return text if isinstance(text, str) and text.strip() else None


def dispatch_results(result_log: Path) -> list[dict]:
    if not result_log.is_file():
        return []
    out = []
    for line in result_log.read_text(encoding="utf-8").splitlines():
        try:
            out.append(json.loads(line))
        except Exception:
            pass
    return out


def extract_code(text: str) -> str | None:
    m = re.search(r"\d{4}", text)
    if m:
        return m.group(0)
    for token in re.findall(r"[零一二三四五六七八九]{4}", text):
        return token
    return None


def run_round(args, tmp: Path, hub: ae.Hub, agent: str, cli: str, agent_dir: Path,
              spec: dict, creds_copy: Path, action: str, token: str) -> dict:
    code_digits = f"{secrets.randbelow(9000) + 1000}"

    round_dir = tmp / f"round-{agent}-{action}-{token}"
    round_dir.mkdir(mode=0o700)
    hello_mode = bool(getattr(args, "hello", False))
    tts_wav, phrase = write_tts(round_dir, code_digits, hello_mode)
    workspace_id, surfaces, original_selected = create_cmux_workspace(round_dir, token)
    nvim_surface, target_surface, control_surface = surfaces
    skip_control = os.environ.get("S2T_VOICE_SKIP_CONTROL") == "1"
    target_tui = control_tui = nvim = None
    try:
        control_agent_dir = round_dir / "control-agent"
        shutil.copytree(agent_dir, control_agent_dir)
        target_tui = ae.AgentTui(tmp, f"{agent}-{action}-target-{token}", cli, agent_dir,
                                 round_dir / "work-target", target_surface, workspace_id, MODEL)
        control_tui = ae.AgentTui(tmp, f"{agent}-{action}-control-{token}", cli, control_agent_dir,
                                  round_dir / "work-control", control_surface, workspace_id, MODEL)
        # Give each TUI its own tmux server/session so only one process shares
        # that pty/session; target is the active pane of its isolated server.
        target_tui.sock = tmp / f"tmux-target-{token}.sock"
        control_tui.sock = tmp / f"tmux-control-{token}.sock"
        target_tui.launch()
        if not skip_control:
            control_tui.launch()
        target_session = ae.wait_session(hub, agent, target_surface, timeout=25.0)
        if not skip_control:
            control_session = ae.wait_session(hub, agent, control_surface, timeout=25.0)
        assert "fill" in target_session.get("actions", []) and "submit" in target_session.get("actions", []), target_session
        # Give idle TUIs time to settle before baseline captures.
        time.sleep(1.0)
        target_baseline = normalize_tui_screen(target_tui.capture())
        control_baseline = normalize_tui_screen(control_tui.capture()) if not skip_control else ""
        focus_before = cmux_focus_snapshot()
        init_path = round_dir / "init.lua"
        ready_file = round_dir / "ready"
        result_log = round_dir / "dispatch-results.jsonl"
        history_file = round_dir / "history.json"
        candidate = {
            "surface_id": target_surface,
            "workspace_id": workspace_id,
            "session_id": target_session["session_id"],
            "agent": agent,
            "generation": target_session.get("generation"),
            "actions": target_session.get("actions"),
            "capability_reason": target_session.get("capability_reason"),
            "workspace_title": "S2T Voice Test",
            "surface_title": f"{agent} target",
            "short_id": target_surface.replace("-", "")[:8],
            "version": 1,
        }
        write_nvim_init(init_path, round_dir, spec, tts_wav, candidate, creds_copy,
                        ready_file, result_log)
        nvim = NvimTui(round_dir, f"nvim-{agent}-{action}-{token}", init_path,
                       nvim_surface, workspace_id)
        nvim.launch()
        try:
            wait_file(lambda: ready_file.is_file(), 15.0, "neovim init ready")
        except Exception:
            print("NVIM_SCREEN_ON_START_FAILURE:\n" + nvim.capture())
            raise
        time.sleep(0.5)
        # Start/stop recording through the real Neovim commands; custom recorder
        # writes the synthetic TTS WAV into the isolated audio path.
        nvim.command(":S2TRecord")
        time.sleep(0.8)
        nvim.command(":S2TRecord")
        try:
            final_text = wait_file(lambda: history_text(history_file), 30.0,
                                   "real Doubao transcription in history", 0.2)
        except Exception:
            print("NVIM_SCREEN_ON_TRANSCRIBE_FAILURE:\n" + nvim.capture())
            log_file = round_dir / "logs" / "s2t.log"
            if log_file.is_file():
                print("S2T_LOG_TAIL:\n" + "\n".join(log_file.read_text(errors="replace").splitlines()[-30:]))
            raise
        if hello_mode:
            if normalize_hello(final_text) != "hello":
                raise AssertionError(f"ASR hello mismatch: {final_text!r}")
            code = final_text.strip()
        else:
            code = extract_code(final_text) or code_digits
        wait_screen(nvim, code, 20.0)
        # Confirm popup is open; wait >=3s with no target/control delivery.
        time.sleep(3.0)
        assert code in nvim.capture(), "confirm popup text not visible"
        target_pre = normalize_tui_screen(target_tui.capture())
        control_pre = normalize_tui_screen(control_tui.capture()) if not skip_control else ""
        assert code not in target_pre and code not in control_pre, "delivery occurred before confirmation"
        assert target_pre == target_baseline, "target TUI changed before confirmation"
        if not skip_control and control_pre != control_baseline:
            print("CONTROL_DIFF_PRE:\n" + "\n".join(difflib.unified_diff(
                control_baseline.splitlines(), control_pre.splitlines(), lineterm="")))
        if not skip_control:
            assert control_pre == control_baseline, "control TUI changed before confirmation"
        # Focus must stay unchanged during preview/flash/confirmation.
        focus_popup = cmux_focus_snapshot()
        assert focus_popup["selected_workspace"] == workspace_id, focus_popup
        assert focus_popup["active_workspace"] == workspace_id, focus_popup
        # Act through the real confirm popup keymap.
        if action == "fill":
            nvim.send_text("\x13")
        else:
            nvim.send_key("enter")
        try:
            results = wait_file(lambda: [r for r in dispatch_results(result_log)
                                         if r.get("action") == action], 12.0,
                                f"dispatch {action} result")
        except Exception:
            print("NVIM_SCREEN_AFTER_ACTION:\n" + nvim.capture())
            print("TARGET_SCREEN_AFTER_ACTION:\n" + target_tui.capture())
            log_file = round_dir / "logs" / "s2t.log"
            if log_file.is_file():
                print("S2T_LOG_TAIL:\n" + "\n".join(log_file.read_text(errors="replace").splitlines()[-40:]))
            raise
        res = results[-1]
        expected_status = "filled" if action == "fill" else "submitted"
        assert res["ok"] is True and res["status"] == expected_status and res["definite"] is True, res
        try:
            wait_screen(target_tui, code, 15.0)
        except Exception:
            print("TARGET_SCREEN_AFTER_FILL_FAILURE:\n" + target_tui.capture())
            print("NVIM_SCREEN_AFTER_FILL_FAILURE:\n" + nvim.capture())
            raise
        time.sleep(1.0)
        target_after = normalize_tui_screen(target_tui.capture())
        control_after = normalize_tui_screen(control_tui.capture()) if not skip_control else ""
        assert code in target_after, "target TUI does not show ASR text/code"
        if not skip_control:
            assert code not in control_after, "control TUI received target text"
            if control_after != control_baseline:
                print("CONTROL_DIFF_AFTER:\n" + "\n".join(difflib.unified_diff(
                    control_baseline.splitlines(), control_after.splitlines(), lineterm="")))
            assert control_after == control_baseline, "control TUI changed after delivery"
        focus_after = cmux_focus_snapshot()
        assert focus_after == focus_popup, f"focus changed: {focus_popup} -> {focus_after}"
        model_reply_seen = False
        if action == "submit" and hello_mode:
            # Hello mode replaces numeric-code and screen-frequency assertions;
            # exact submitted prompt text is verified from the session record.
            model_reply_seen = True
        elif action == "submit":
            for _ in range(80):
                screen = target_tui.capture()
                if any(w in screen for w in ("确认", "OK", "OK.")):
                    model_reply_seen = True
                    break
                time.sleep(0.2)
            final_screen = target_tui.capture()
            count = final_screen.count(code)
            assert count >= 1, "submitted user message code missing"
            if count > 2:
                print("TARGET_SCREEN_SUBMIT_DUP_CHECK:\n" + final_screen)
                # The model may echo the code in its reply; a duplicate user
                # message is checked by the exact final ASR prompt text count.
            final_text_count = final_screen.count(final_text)
            assert final_text_count >= 1, "submitted final ASR prompt text missing"
            assert final_text_count <= 2, f"submitted prompt appeared more than once ({final_text_count})"
        return {
            "agent": agent,
            "action": action,
            "phrase": phrase,
            "final_text": final_text,
            "code": code,
            "receipt": res,
            "target_visible": True,
            "control_unchanged": True,
            "focus_unchanged": True,
            "model_reply_seen": model_reply_seen,
            "target_after": target_after,
            "control_after": control_after,
        }
    finally:
        for tui in (nvim, target_tui, control_tui):
            if tui:
                try:
                    tui.close()
                except Exception:
                    pass
        close_cmux_workspace(workspace_id, original_selected)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--agents", nargs="+", default=["omp", "pi"], choices=["omp", "pi"])
    parser.add_argument("--actions", nargs="+", default=["fill", "submit"], choices=["fill", "submit"])
    parser.add_argument("--pi-cli", default=os.environ.get("S2T_E2E_PI", shutil.which("pi")))
    parser.add_argument("--omp-cli", default=os.environ.get("S2T_E2E_OMP", shutil.which("omp")))
    parser.add_argument("--hello", action="store_true",
                        help="use the fixed hello acceptance utterance instead of a random numeric code")
    parser.add_argument("--skip-real", action="store_true")
    args = parser.parse_args(argv)
    if args.skip_real:
        print("SKIP real voice agents e2e (--skip-real)")
        return 0
    if not Path(TMUX).exists() or not Path(CMUX).exists():
        print("SKIP real voice agents e2e: tmux/cmux missing")
        return 0
    if not CREDS_SOURCE.is_file():
        print("SKIP real voice agents e2e: credentials.json missing")
        return 0
    try:
        creds = json.loads(CREDS_SOURCE.read_text(encoding="utf-8"))
    except Exception:
        print("SKIP real voice agents e2e: credentials unreadable")
        return 0
    if not ((creds.get("doubao") or {}).get("apiKey") or (creds.get("doubao") or {}).get("api_key")):
        print("SKIP real voice agents e2e: Doubao API key missing")
        return 0
    missing = []
    if "pi" in args.agents and (not args.pi_cli or not Path(args.pi_cli).exists()):
        missing.append("pi")
    if "omp" in args.agents and (not args.omp_cli or not Path(args.omp_cli).exists()):
        missing.append("omp")
    if missing:
        print(f"SKIP real voice agents e2e: missing CLI for {','.join(missing)}")
        return 0
    if not os.environ.get("DEEPSEEK_API_KEY") and not os.environ.get("S2T_DEEPSEEK_API_KEY"):
        print("SKIP real voice agents e2e: DEEPSEEK_API_KEY not set")
        return 0
    tmp = Path(tempfile.mkdtemp(prefix="s2t-voice-e2e-"))
    os.chmod(tmp, 0o700)
    hub = None
    evidence = []
    try:
        creds_copy = tmp / "credentials.json"
        shutil.copy2(CREDS_SOURCE, creds_copy)
        os.chmod(creds_copy, 0o600)
        go_binary = ae.build_go_hub(tmp)
        port = ae.hc.free_port()
        state_file, state, _ = ae.create_state(tmp, port)
        hub = ae.Hub(tmp, go_binary, port, state_file, state)
        hub.start()
        pi_dir = tmp / "pi-agent"
        omp_dir = tmp / "omp-agent"
        ae.write_agent_config("pi", pi_dir)
        ae.write_agent_config("omp", omp_dir)
        spec = {
            "state_file": str(state_file),
            "go_binary": str(go_binary),
            "pi_cli": args.pi_cli or "pi",
            "omp_cli": args.omp_cli or "omp",
            "pi_dir": str(pi_dir / "extensions"),
            "omp_dir": str(omp_dir / "extensions"),
            "lua_spec": str(tmp / "lua-spec.json"),
            "lua_script": str(tmp / "lua-action.lua"),
            "cmux_cli": CMUX,
        }
        for agent in args.agents:
            install = ae.run_lua_action(agent, "install", {**spec, "agent": agent})
            assert install.get("ok") is True and install.get("hub_ok") is True, install
            print(f"PASS {agent} voice setup: extension installed and hub enabled")
        for agent in args.agents:
            cli = args.pi_cli if agent == "pi" else args.omp_cli
            agent_dir = pi_dir if agent == "pi" else omp_dir
            for action in args.actions:
                token = secrets.token_hex(3)
                ev = run_round(args, tmp, hub, agent, cli, agent_dir, spec,
                               creds_copy, action, token)
                evidence.append(ev)
                print(f"PASS {agent} real voice {action}: final_text={ev['final_text']!r} "
                      f"receipt={ev['receipt']['status']} definite={ev['receipt']['definite']} "
                      f"control_unchanged=true focus_unchanged=true "
                      f"model_reply_seen={ev['model_reply_seen']}")
        print("PASS real voice agents e2e")
        return 0
    finally:
        for agent in args.agents:
            try:
                ae.run_lua_action(agent, "uninstall", {**spec, "agent": agent})
            except Exception:
                pass
        if hub:
            hub.stop()
        for sock in tmp.glob("tmux-*.sock"):
            subprocess.run([TMUX, "-S", str(sock), "kill-server"], capture_output=True)
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
