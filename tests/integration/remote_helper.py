#!/usr/bin/env python3
"""Integration tests for scripts/s2t-remote.py against an isolated HOME with a
real Python receiver hub and a real tmux server/pane on this machine.

This is a localhost precheck for the helper protocol (length limits, op
whitelist, host instance/request correlation, verify-before-deliver and hub
autostart). Real cross-host OpenSSH acceptance is performed separately.
"""
from __future__ import annotations

import json
import os
import secrets
import select
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[2]
HUB_SCRIPT = ROOT / "lua" / "s2t" / "output" / "claude_receiver_hub.py"
HELPER = ROOT / "scripts" / "s2t-remote.py"
sys.path.insert(0, str(ROOT / "tests" / "integration"))
import hub_contract as hc  # noqa: E402


def read_json_line(proc, timeout: float = 8.0) -> tuple[dict | None, bytes]:
    ready, _, _ = select.select([proc.stdout], [], [], timeout)
    if not ready:
        raise AssertionError("timed out reading helper frame")
    raw = proc.stdout.readline()
    if not raw:
        return None, b""
    obj = None
    try:
        obj = json.loads(raw.decode("utf-8"))
    except Exception:
        pass
    return obj, raw


def send_frame(proc, obj: dict) -> None:
    proc.stdin.write((json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8"))
    proc.stdin.flush()


def spawn_helper(env: dict, extra_args: list[str] | None = None) -> subprocess.Popen:
    return subprocess.Popen(
        [sys.executable, str(HELPER)] + (extra_args or ["serve"]),
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        env=env, bufsize=0,
    )


def stop_proc(proc: subprocess.Popen | None) -> None:
    if proc is None:
        return
    if proc.poll() is None:
        try:
            proc.terminate()
            proc.wait(timeout=2)
        except Exception:
            try:
                proc.kill()
                proc.wait(timeout=2)
            except Exception:
                pass
    for stream in (proc.stdin, proc.stdout, proc.stderr):
        try:
            if stream:
                stream.close()
        except Exception:
            pass


def helper_env(home: Path, sessions_dir: Path, tmux_bin: str) -> dict:
    env = dict(os.environ)
    env["HOME"] = str(home)
    for key in ("XDG_DATA_HOME", "S2T_REMOTE_DATA_DIR", "S2T_REMOTE_STATE_FILE", "S2T_REMOTE_HUB_SCRIPT",
                "S2T_REMOTE_HUB_BIN", "S2T_REMOTE_TMUX_SOCKET"):
        env.pop(key, None)
    env["S2T_TMUX_BIN"] = tmux_bin
    env["S2T_CLAUDE_SESSIONS_DIR"] = str(sessions_dir)
    return env


def test_protocol_edges(tmp: Path) -> None:
    empty_home = tmp / "empty-home"
    empty_home.mkdir(mode=0o700)
    tmux_bin = hc.find_tmux_binary()
    env = helper_env(empty_home, empty_home / "sessions", tmux_bin or "tmux")
    # Unsupported operation is rejected by the op whitelist.
    proc = spawn_helper(env)
    send_frame(proc, {"op": "install", "rid": "x"})
    reply, _ = read_json_line(proc)
    assert reply and reply.get("ok") is False and reply.get("code") == "unsupported_op", reply
    proc.wait(timeout=3)
    assert proc.returncode == 2, proc.returncode
    stop_proc(proc)
    # Oversized frame rejected.
    proc = spawn_helper(env)
    proc.stdin.write(b'{"op":"list","rid":"x","pad":"' + b"a" * 70000 + b'"}\n')
    proc.stdin.flush()
    reply, _ = read_json_line(proc)
    assert reply and reply.get("code") == "frame_too_large", reply
    proc.wait(timeout=3)
    assert proc.returncode == 2, proc.returncode
    stop_proc(proc)
    # Invalid JSON rejected.
    proc = spawn_helper(env)
    proc.stdin.write(b"not json at all\n")
    proc.stdin.flush()
    reply, _ = read_json_line(proc)
    assert reply and reply.get("code") == "invalid_json", reply
    proc.wait(timeout=3)
    stop_proc(proc)
    # Read-only diagnose with no state creates nothing and contains no secrets.
    diag = subprocess.run([sys.executable, str(HELPER), "diagnose"], env=env,
                          capture_output=True, text=True, timeout=5)
    assert diag.returncode == 0, diag.stderr
    data = json.loads(diag.stdout)
    assert data["ok"] is True
    assert data["installed"]["hub_state"] is False
    assert not (empty_home / ".local" / "share" / "nvim" / "s2t" / "claude-receiver.json").exists()


def test_real_helper_flow(tmp: Path) -> None:
    tmux_bin = hc.find_tmux_binary()
    if not tmux_bin:
        print("SKIP remote helper real flow (tmux not installed)")
        return
    home = tmp / "home"
    home.mkdir(mode=0o700)
    sessions_dir = home / ".claude" / "sessions"
    sessions_dir.mkdir(parents=True, mode=0o700)
    data = home / ".local" / "share" / "nvim" / "s2t"
    data.mkdir(parents=True, mode=0o700)
    port = hc.free_port()
    state_file = data / "claude-receiver.json"
    proc = subprocess.run([
        sys.executable, str(HUB_SCRIPT), "setup",
        "--state-file", str(state_file),
        "--plugin-dir", str(home / "plugin"),
        "--port", str(port),
        "--claude-sessions-dir", str(sessions_dir),
        "--skip-plugin",
    ], capture_output=True, text=True, timeout=15)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    state = hc.read_json(state_file)
    assert state and state.get("control_token") and state.get("bootstrap_token")
    env = helper_env(home, sessions_dir, tmux_bin)
    server = hc.TmuxServer(tmux_bin, prefix="s2t-helper-tmux-")
    helpers: list[subprocess.Popen] = []
    try:
        server.start()
        # First list autostarts an isolated same-user hub detached from helper.
        h1 = spawn_helper(env)
        helpers.append(h1)
        send_frame(h1, {"op": "list", "rid": "list-1", "protocol": 1})
        reply, raw = read_json_line(h1, timeout=10.0)
        assert reply and reply.get("ok") is True and reply.get("rid") == "list-1", reply
        assert reply.get("host"), reply
        assert reply.get("instance_id") == state["instance_id"], reply
        for secret in (state["control_token"], state["bootstrap_token"]):
            assert secret.encode() not in raw, "secret leaked in list response"
        h1.wait(timeout=3)
        assert h1.returncode == 0, h1.returncode
        stop_proc(h1)
        # Hub is now reachable with verified proof.
        health, err = None, None
        deadline = time.monotonic() + 4.0
        while time.monotonic() < deadline:
            cfg = SimpleNamespace(port=port)
            try:
                import http.client
                import hashlib
                import hmac as _hmac
                challenge = secrets.token_hex(8)
                conn = http.client.HTTPConnection("127.0.0.1", port, timeout=0.5)
                conn.request("GET", "/health?challenge=" + challenge)
                resp = conn.getresponse()
                health = json.loads(resp.read().decode())
                conn.close()
                expected = _hmac.new(state["control_token"].encode(),
                                     ("s2t-health-v2\n" + challenge).encode(),
                                     hashlib.sha256).hexdigest()
                assert health.get("instance_id") == state["instance_id"]
                assert health.get("proof") == expected
                break
            except Exception as exc:
                err = exc
                health = None
                time.sleep(0.1)
        assert health is not None, f"helper did not start verified hub: {err}"
        assert "tmux_v1" in (health.get("capabilities") or []), health
        # Spawn a real tmux pane with the fake Claude session reporting tmux location.
        fakehub = SimpleNamespace(
            tmp=tmp, url=state.get("url") or f"http://127.0.0.1:{port}",
            state={"bootstrap_token": state["bootstrap_token"],
                   "plugin_template_version": state.get("plugin_template_version", "0.4.0")},
            sessions_dir=sessions_dir,
        )
        agent = hc.TmuxAgent(fakehub, "remote-helper-session")
        server.start_command("agent", agent.argv)
        info = agent.info(timeout=8.0)
        session_box = {}

        def find_live():
            st, data = hc.signed_request(port, "/status", {}, "control",
                                         state["control_token"], timeout=2.0)
            if st != 200 or not data:
                return False
            for row in data.get("sessions", []):
                if row.get("session_id") == "remote-helper-session" and row.get("live") is True:
                    session_box["row"] = row
                    return True
            return False
        hc.wait_until(find_live, 6.0, msg="fake tmux session live")
        session_row = session_box["row"]
        target = {
            "session_id": "remote-helper-session",
            "agent": "claude",
            "generation": session_row["generation"],
            "location": session_row["location"],
            "source": "ssh",
        }
        # Verify ready -> deliver on the same stdio channel.
        h2 = spawn_helper(env)
        helpers.append(h2)
        send_frame(h2, {"op": "verify", "rid": "rid-1", "protocol": 1, "target": target})
        ready, raw = read_json_line(h2, timeout=8.0)
        assert ready and ready.get("ok") is True and ready.get("rid") == "rid-1", ready
        assert ready.get("ready") is True, ready
        assert ready.get("host"), ready
        assert ready.get("instance_id") == state["instance_id"], ready
        token = ready.get("auth_token")
        assert isinstance(token, str) and len(token) >= 16
        binding = ready.get("binding") or {}
        assert binding.get("session_id") == "remote-helper-session"
        assert binding.get("location", {}).get("pane_id") == session_row["location"]["pane_id"]
        assert "fill" in (binding.get("actions") or [])
        for secret in (state["control_token"], state["bootstrap_token"], info["session_secret"]):
            assert secret.encode() not in raw, "secret leaked in verify response"
        assert b"hello remote" not in raw
        send_frame(h2, {
            "op": "deliver", "rid": "rid-1", "auth_token": token,
            "request_id": "rid-1", "target_version": 1, "action": "fill",
            "text": "hello remote helper", "timeout_ms": 3000,
        })
        reply, raw2 = read_json_line(h2, timeout=10.0)
        assert reply and reply.get("ok") is True and reply.get("rid") == "rid-1", reply
        assert reply.get("request_id") == "rid-1", reply
        assert reply.get("host"), reply
        assert reply.get("instance_id") == state["instance_id"], reply
        receipt = reply.get("receipt") or {}
        assert receipt.get("ok") is True and receipt.get("status") == "filled", receipt
        assert receipt.get("request_id") == "rid-1" and receipt.get("action") == "fill", receipt
        for secret in (state["control_token"], state["bootstrap_token"], info["session_secret"]):
            assert secret.encode() not in raw2, "secret leaked in deliver response"
        assert b"hello remote helper" not in raw2, "prompt text echoed back"
        h2.wait(timeout=3)
        assert h2.returncode == 0
        stop_proc(h2)
        hc.wait_until(lambda: len(agent.delivered()) >= 1, 4.0, msg="delivered event")
        delivered = agent.delivered()
        assert len(delivered) == 1 and delivered[0]["text"] == "hello remote helper", delivered
        # Verify then close the channel without deliver: zero delivery.
        h3 = spawn_helper(env)
        helpers.append(h3)
        send_frame(h3, {"op": "verify", "rid": "rid-2", "protocol": 1, "target": target})
        ready3, _ = read_json_line(h3, timeout=8.0)
        assert ready3 and ready3.get("ready") is True, ready3
        h3.stdin.close()
        h3.wait(timeout=5)
        assert h3.returncode == 0
        stop_proc(h3)
        time.sleep(0.3)
        assert len(agent.delivered()) == 1, "verify without deliver must not deliver body"
        # Invalid channel authorization is rejected before hub delivery.
        h4 = spawn_helper(env)
        helpers.append(h4)
        send_frame(h4, {"op": "verify", "rid": "rid-3", "protocol": 1, "target": target})
        ready4, _ = read_json_line(h4, timeout=8.0)
        assert ready4 and ready4.get("ready") is True
        send_frame(h4, {
            "op": "deliver", "rid": "rid-3", "auth_token": "wrong-token",
            "request_id": "rid-3", "target_version": 1, "action": "fill",
            "text": "must not deliver", "timeout_ms": 1500,
        })
        bad_reply, _ = read_json_line(h4, timeout=8.0)
        assert bad_reply and bad_reply.get("ok") is False and bad_reply.get("code") == "authorization_invalid", bad_reply
        h4.wait(timeout=3)
        stop_proc(h4)
        time.sleep(0.3)
        assert len(agent.delivered()) == 1, "invalid token must not deliver"
        # Stale target location is rejected ready=false without touching sessions.
        h5 = spawn_helper(env)
        helpers.append(h5)
        stale = dict(target)
        stale["location"] = {**target["location"], "pane_id": "%9999"}
        send_frame(h5, {"op": "verify", "rid": "rid-4", "protocol": 1, "target": stale})
        stale_reply, _ = read_json_line(h5, timeout=8.0)
        assert stale_reply and stale_reply.get("ok") is True and stale_reply.get("ready") is False, stale_reply
        assert stale_reply.get("code") in ("target_missing", "target_unavailable"), stale_reply
        h5.wait(timeout=3)
        stop_proc(h5)
        # Diagnose report is read-only and secret-free.
        diag = subprocess.run([sys.executable, str(HELPER), "diagnose"], env=env,
                              capture_output=True, text=True, timeout=5)
        assert diag.returncode == 0, diag.stderr
        assert state["control_token"] not in diag.stdout
        assert state["bootstrap_token"] not in diag.stdout
        ddata = json.loads(diag.stdout)
        assert ddata["installed"]["hub_state"] is True
        assert ddata["system"]["tmux"]
    finally:
        for h in helpers:
            stop_proc(h)
        try:
            hc.signed_request(port, "/control/shutdown", {"drain_ms": 80}, "control",
                              state["control_token"], timeout=2.0)
        except Exception:
            pass
        try:
            server.cleanup()
        except Exception:
            pass
        time.sleep(0.3)
        shutil.rmtree(tmp, ignore_errors=True)


def main() -> int:
    tmp = Path(tempfile.mkdtemp(prefix="s2t-remote-helper-test-"))
    try:
        test_protocol_edges(tmp)
        print("PASS remote helper: protocol_edges")
        test_real_helper_flow(tmp)
        print("PASS remote helper: real_helper_flow")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
