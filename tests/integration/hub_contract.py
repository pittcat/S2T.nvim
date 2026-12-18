#!/usr/bin/env python3
"""Black-box protocol contract tests for the S2T Claude receiver hub.

Runs the same vectors against the Python hub and the Go hub (when available) by
launching real hub processes and fake Claude session processes. The fake
sessions supply OS process identity (lsof/ps/session registry) and protocol load
only; they do not substitute for real Claude Code hook verification.

Usage:
  python3 tests/integration/hub_contract.py [--backends python go] [--go-binary PATH]
"""
from __future__ import annotations

import argparse
import fcntl
import hashlib
import hmac
import http.client
import json
import os
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HUB_SCRIPT = ROOT / "lua" / "s2t" / "output" / "claude_receiver_hub.py"
AGENT = ROOT / "tests" / "fixtures" / "claude_session.py"


def free_port() -> int:
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def now_ms() -> int:
    return int(time.time() * 1000)


def read_json(path: Path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return None


def write_json_private(path: Path, obj: dict) -> None:
    tmp = path.with_name(path.name + ".tmp." + secrets.token_hex(4))
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=False, indent=2)
        f.write("\n")
    os.replace(tmp, path)
    os.chmod(path, 0o600)


def wait_until(pred, timeout: float, interval: float = 0.02, msg: str = "condition"):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        try:
            val = pred()
            if val:
                return val
        except Exception as exc:
            last = exc
        time.sleep(interval)
    raise AssertionError(f"timed out waiting for {msg}" + (f" ({last})" if last else ""))


def http_request(port: int, method: str, path: str, body: bytes | None = None,
                 headers: dict | None = None, timeout: float = 5.0):
    hdrs = {"Connection": "close"}
    if headers:
        hdrs.update(headers)
    conn = http.client.HTTPConnection("127.0.0.1", int(port), timeout=timeout)
    try:
        conn.request(method, path, body=body, headers=hdrs)
        resp = conn.getresponse()
        raw = resp.read()
        data = None
        if raw:
            try:
                data = json.loads(raw.decode("utf-8"))
            except Exception:
                data = None
        return resp.status, data, dict(resp.getheaders())
    finally:
        try:
            conn.close()
        except Exception:
            pass


def send_health(port: int, challenge: str | None = None, timeout: float = 2.0):
    path = "/health"
    if challenge is not None:
        path += "?challenge=" + challenge
    return http_request(port, "GET", path, timeout=timeout)


def auth_headers(method: str, path: str, raw: bytes, role: str, secret: str,
                 key_id: str | None = None, nonce: str | None = None,
                 ts: str | None = None) -> dict[str, str]:
    nonce = nonce or secrets.token_hex(16)
    ts = ts or str(now_ms())
    canonical = "\n".join([
        "s2t-receiver-v2", method.upper(), path, role, nonce, ts,
        hashlib.sha256(raw).hexdigest(),
    ])
    mac = hmac.new(secret.encode("utf-8"), canonical.encode("utf-8"), hashlib.sha256).hexdigest()
    headers = {
        "Content-Type": "application/json",
        "X-S2T-Protocol": "2",
        "X-S2T-Role": role,
        "X-S2T-Nonce": nonce,
        "X-S2T-Ts": ts,
        "X-S2T-Mac": mac,
    }
    if key_id:
        headers["X-S2T-Key"] = key_id
    return headers


def signed_request(port: int, path: str, payload: dict, role: str, secret: str,
                   key_id: str | None = None, timeout: float = 8.0,
                   nonce: str | None = None, ts: str | None = None,
                   raw_override: bytes | None = None):
    raw = raw_override if raw_override is not None else json.dumps(
        payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    headers = auth_headers("POST", path, raw, role, secret, key_id, nonce, ts)
    status, data, resp_headers = http_request(port, "POST", path, body=raw,
                                              headers=headers, timeout=timeout)
    return status, data


def health_proof(secret: str, challenge: str) -> str:
    return hmac.new(secret.encode(), ("s2t-health-v2\n" + challenge).encode(),
                    hashlib.sha256).hexdigest()


class Agent:
    def __init__(self, hub: "HubProc", session_id: str, surface_id: str,
                 workspace_id: str, *,
                 events: bool = True,
                 protocol: str = "v2",
                 extra_args: list[str] | None = None,
                 env_remove_cmux: bool = False):
        self.hub = hub
        self.session_id = session_id
        self.surface_id = surface_id
        self.workspace_id = workspace_id
        suffix = uuid.uuid4().hex[:8]
        self.events_path = hub.tmp / f"events-{suffix}.jsonl"
        self.stats_path = hub.tmp / f"stats-{suffix}.json"
        self.info_path = hub.tmp / f"info-{suffix}.json"
        cmd = [
            sys.executable, str(AGENT),
            "--url", hub.url,
            "--protocol", protocol,
            "--bootstrap-token", hub.state["bootstrap_token"],
            "--sessions-dir", str(hub.sessions_dir),
            "--session-id", session_id,
            "--surface-id", surface_id,
            "--workspace-id", workspace_id,
            "--stats-file", str(self.stats_path),
            "--info-file", str(self.info_path),
        ]
        if events:
            cmd += ["--events", str(self.events_path)]
        if extra_args:
            cmd += extra_args
        env = dict(os.environ)
        if env_remove_cmux:
            env.pop("CMUX_SURFACE_ID", None)
            env.pop("CMUX_WORKSPACE_ID", None)
        else:
            env["CMUX_SURFACE_ID"] = surface_id
            env["CMUX_WORKSPACE_ID"] = workspace_id
        self.proc = subprocess.Popen(cmd, cwd=str(ROOT), env=env,
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def info(self, timeout: float = 5.0) -> dict:
        wait_until(lambda: self.info_path.is_file(), timeout, msg="agent info file")
        data = read_json(self.info_path)
        if not data:
            raise AssertionError("agent info file empty")
        return data

    def events(self) -> list[dict]:
        if not self.events_path.exists():
            return []
        out = []
        for line in self.events_path.read_text(encoding="utf-8").splitlines():
            if line.strip():
                try:
                    out.append(json.loads(line))
                except Exception:
                    pass
        return out

    def wait_event(self, name: str, count: int = 1, timeout: float = 5.0) -> list[dict]:
        def check():
            evs = [e for e in self.events() if e.get("event") == name]
            return evs if len(evs) >= count else None
        return wait_until(check, timeout, msg=f"event {name} x{count}")

    def wait_registered(self, timeout: float = 5.0) -> None:
        def check():
            st = read_json(self.stats_path)
            return st and st.get("registered") is True
        wait_until(check, timeout, msg="agent registered")

    def stop(self) -> None:
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=2)


class HubProc:
    def __init__(self, backend: str = "python", binary: str | None = None, *,
                 overrides: dict | None = None,
                 legacy_compat: bool = False,
                 test_faults: bool = False,
                 start: bool = True):
        self.backend = backend
        self.binary = binary
        self.tmp = Path(tempfile.mkdtemp(prefix=f"s2t-contract-{backend}-"))
        os.chmod(self.tmp, 0o700)
        self.state_file = self.tmp / "claude-receiver.json"
        self.plugin_dir = self.tmp / "plugin"
        self.sessions_dir = self.tmp / "sessions"
        self.sessions_dir.mkdir(mode=0o700)
        self.port = free_port()
        self.url = f"http://127.0.0.1:{self.port}"
        self.legacy_compat = legacy_compat
        self.test_faults = test_faults
        self.proc: subprocess.Popen | None = None
        self.agents: list[Agent] = []
        self.out_path = self.tmp / "hub.out"
        self.err_path = self.tmp / "hub.err"
        self.state: dict = {}
        self.setup(overrides or {})
        if start:
            self.start()

    def setup(self, overrides: dict):
        proc = subprocess.run([
            sys.executable, str(HUB_SCRIPT), "setup",
            "--state-file", str(self.state_file),
            "--plugin-dir", str(self.plugin_dir),
            "--port", str(self.port),
            "--claude-sessions-dir", str(self.sessions_dir),
        ], cwd=str(ROOT), capture_output=True, text=True, timeout=20)
        if proc.returncode != 0:
            raise RuntimeError(f"setup failed: {proc.stderr}\n{proc.stdout}")
        state = read_json(self.state_file)
        if not state:
            raise RuntimeError("state missing")
        state.update(overrides)
        write_json_private(self.state_file, state)
        self.state = state
        self.url = state.get("url", self.url)

    def hub_cmd(self) -> list[str]:
        if self.backend == "go":
            if not self.binary:
                raise RuntimeError("go binary not configured")
            cmd = [self.binary, "serve", "--state-file", str(self.state_file)]
        else:
            cmd = [sys.executable, str(HUB_SCRIPT), "serve", "--state-file", str(self.state_file)]
        if self.legacy_compat:
            cmd.append("--legacy-compat")
        if self.test_faults:
            cmd.append("--test-faults")
        cmd.append("--managed")
        return cmd

    def start(self, extra_args: list[str] | None = None) -> None:
        cmd = self.hub_cmd() + (extra_args or [])
        self.out_file = self.out_path.open("w")
        self.err_file = self.err_path.open("w")
        self.proc = subprocess.Popen(cmd, cwd=str(ROOT), stdout=self.out_file,
                                     stderr=self.err_file)
        wait_until(self._health_ok, 8.0, msg=f"{self.backend} hub ready")

    def _health_ok(self):
        if self.proc and self.proc.poll() is not None:
            raise RuntimeError(f"hub exited {self.proc.returncode}: {self.err_text()}")
        try:
            status, data, _ = send_health(self.port, timeout=0.3)
            return status == 200 and data and data.get("service") == "s2t-claude-receiver"
        except Exception:
            return False

    def err_text(self) -> str:
        try:
            return self.err_path.read_text(encoding="utf-8")
        except Exception:
            return ""

    def out_text(self) -> str:
        try:
            return self.out_path.read_text(encoding="utf-8")
        except Exception:
            return ""

    def spawn_agent(self, session_id: str | None = None, surface_id: str | None = None,
                    workspace_id: str | None = None, **kwargs) -> Agent:
        sid = session_id or f"sess-{uuid.uuid4().hex[:8]}"
        surface = surface_id or f"surf-{uuid.uuid4().hex[:8]}"
        ws = workspace_id or f"ws-{uuid.uuid4().hex[:8]}"
        agent = Agent(self, sid, surface, ws, **kwargs)
        self.agents.append(agent)
        return agent

    def register_no_poll_agent(self) -> tuple[Agent, dict, dict]:
        agent = self.spawn_agent(extra_args=["--no-poll"])
        agent.wait_registered()
        info = agent.info()
        target = {
            "session_id": agent.session_id,
            "surface_id": agent.surface_id,
            "workspace_id": agent.workspace_id,
        }
        return agent, info, target

    def control(self, payload: dict, timeout: float = 8.0):
        return signed_request(self.port, "/request", payload, "control",
                              self.state["control_token"], timeout=timeout)

    def status(self):
        return signed_request(self.port, "/status", {}, "control",
                              self.state["control_token"])

    def stop(self, graceful: bool = True) -> None:
        for agent in self.agents:
            try:
                agent.stop()
            except Exception:
                pass
        self.agents = []
        if self.proc and self.proc.poll() is None:
            if graceful:
                try:
                    signed_request(self.port, "/control/shutdown", {"drain_ms": 100},
                                   "control", self.state["control_token"], timeout=2.0)
                except Exception:
                    pass
                try:
                    self.proc.wait(timeout=4.0)
                except subprocess.TimeoutExpired:
                    self.proc.terminate()
                    try:
                        self.proc.wait(timeout=2.0)
                    except subprocess.TimeoutExpired:
                        self.proc.kill()
            else:
                self.proc.kill()
                self.proc.wait(timeout=2)
        for f in (getattr(self, "out_file", None), getattr(self, "err_file", None)):
            try:
                if f:
                    f.close()
            except Exception:
                pass
        if self.proc:
            self.proc = None
        self._closed = True

    def cleanup(self) -> None:
        try:
            self.stop()
        except Exception:
            pass
        shutil.rmtree(self.tmp, ignore_errors=True)

    def fresh(self, overrides: dict | None = None, **kwargs) -> "HubProc":
        """Stop this hub (if running) and start a fresh state/port hub with same primitive."""
        self.stop()
        new = HubProc(self.backend, self.binary, overrides=overrides, **kwargs)
        return new


# ---------- test helpers ----------
def _result_body(request_id: str, target_version, action: str, ok: bool = True,
                 status: str | None = None, definite: bool = True,
                 code: str | None = None) -> dict:
    body = {
        "request_id": request_id,
        "target_version": target_version,
        "action": action,
        "ok": ok,
        "status": status if status is not None else (
            ("filled" if action == "fill" else "submitted") if ok else "failed"),
        "definite": definite,
    }
    if code:
        body["code"] = code
    return body


def send_result(port: int, creds: dict, item: dict, **kwargs):
    return signed_request(port, "/result", _result_body(
        item.get("request_id"), item.get("target_version"), item.get("action"), **kwargs),
        "session", creds["session_secret"], key_id=creds["key_id"])


def raw_poll(port: int, creds: dict, wait_ms: int = 0, timeout: float | None = None):
    payload = {"wait_ms": wait_ms} if wait_ms > 0 else {}
    return signed_request(port, "/poll", payload, "session",
                          creds["session_secret"], key_id=creds["key_id"],
                          timeout=timeout or (wait_ms / 1000.0 + 4.0))


def request_result(port: int, creds: dict, target: dict, *,
                   action: str = "fill", text: str = "hello",
                   timeout_ms: int = 1000, request_id: str | None = None,
                   target_version=1):
    rid = request_id or uuid.uuid4().hex
    payload = {
        "request_id": rid,
        "target_version": target_version,
        "action": action,
        "text": text,
        "target": target,
        "timeout_ms": timeout_ms,
    }
    box: dict = {}

    def worker():
        try:
            box["reply"] = signed_request(port, "/request", payload, "control",
                                          creds["control_token"], timeout=timeout_ms / 1000.0 + 4.0)
        except Exception as exc:
            box["error"] = str(exc)

    thread = threading.Thread(target=worker, daemon=True)
    thread.start()
    # Poll immediately (retry quickly if the pending wasn't attached yet).
    deadline = time.monotonic() + 3.0
    item = None
    while time.monotonic() < deadline:
        st, data = raw_poll(port, creds, wait_ms=200)
        if st == 200 and data and data.get("next"):
            item = data["next"]
            break
        if not thread.is_alive():
            break
        time.sleep(0.01)
    thread.join(timeout=timeout_ms / 1000.0 + 4.0)
    return rid, item, box.get("reply"), thread.is_alive()


# ---------- test vectors ----------
def test_health_and_auth(hub: HubProc) -> None:
    challenge = secrets.token_hex(16)
    status, data, headers = send_health(hub.port, challenge)
    assert status == 200 and data["ok"] is True, (status, data)
    assert data["service"] == "s2t-claude-receiver"
    assert data["protocol"] == 2
    assert data["backend"] == hub.backend
    assert data["instance_id"] == hub.state["instance_id"]
    assert data["challenge"] == challenge
    assert data["proof"] == health_proof(hub.state["control_token"], challenge)
    assert headers.get("X-S2T-Protocol") == "2"
    blob = json.dumps(data)
    for key in ("bootstrap_token", "control_token", hub.state["control_token"],
                hub.state["bootstrap_token"]):
        assert key not in blob, "secret leaked in /health"
    st, bad, _ = send_health(hub.port, "x")
    assert st == 400 and bad["error"] == "invalid_challenge"

    # No auth / wrong token / wrong role / replay / expired / tampered body.
    raw = b"{}"
    st, data, _ = http_request(hub.port, "POST", "/status", body=raw,
                               headers={"Content-Type": "application/json"})
    assert st == 401 and data["error"] == "auth_required"
    st, data = signed_request(hub.port, "/request", {}, "control", "wrong-secret")
    assert st == 401 and data["error"] == "control_auth_failed"
    headers_wrong_role = auth_headers("POST", "/status", raw, "control", hub.state["control_token"])
    headers_wrong_role["X-S2T-Role"] = "bootstrap"
    st, data, _ = http_request(hub.port, "POST", "/status", body=raw,
                               headers=headers_wrong_role)
    assert st == 401 and data["error"] == "invalid_role"

    nonce = secrets.token_hex(16)
    ts = str(now_ms())
    headers = auth_headers("POST", "/status", raw, "control", hub.state["control_token"],
                           nonce=nonce, ts=ts)
    st, data, _ = http_request(hub.port, "POST", "/status", body=raw, headers=headers)
    assert st == 200 and data["ok"] is True
    st, data, _ = http_request(hub.port, "POST", "/status", body=raw, headers=headers)
    assert st == 401 and data["error"] == "replay_detected", (st, data)

    old_ts = str(int(time.time() * 1000) - 120000)
    old_headers = auth_headers("POST", "/status", raw, "control",
                               hub.state["control_token"], ts=old_ts)
    st, data, _ = http_request(hub.port, "POST", "/status", body=raw, headers=old_headers)
    assert st == 401 and data["error"] == "auth_expired", (st, data)

    # Tampered body with valid header signature for a different body.
    good_raw = b'{"x":1}'
    good_headers = auth_headers("POST", "/request", good_raw, "control",
                                hub.state["control_token"])
    st, data, _ = http_request(hub.port, "POST", "/request", body=b'{"x":2}',
                               headers=good_headers)
    assert st == 401 and data["error"] == "control_auth_failed", (st, data)

    # Unsupported protocol version explicitly sent is rejected, never accepted as legacy.
    legacy_raw = json.dumps({"token": "whatever"}).encode()
    st, data, _ = http_request(hub.port, "POST", "/poll", body=legacy_raw,
                               headers={"Content-Type": "application/json"})
    assert st == 401 and data["error"] == "auth_required", (st, data)

    # State/runtime permissions and no secrets in runtime metadata.
    assert (os.stat(hub.state_file).st_mode & 0o077) == 0
    assert (os.stat(hub.state_file.parent).st_mode & 0o077) == 0
    rt = read_json(hub.tmp / "claude-receiver.json.runtime.json")
    assert rt and rt["backend"] == hub.backend and rt["managed"] is True
    rt_blob = json.dumps(rt)
    assert hub.state["control_token"] not in rt_blob and hub.state["bootstrap_token"] not in rt_blob


def test_identity_routing_and_receipts(hub: HubProc) -> None:
    # A and B are real fake session processes; driver keeps their credentials only in memory.
    agent_a, info_a, target_a = hub.register_no_poll_agent()
    agent_b, info_b, target_b = hub.register_no_poll_agent()
    creds_a = {"key_id": info_a["key_id"], "session_secret": info_a["session_secret"],
               "control_token": hub.state["control_token"]}
    creds_b = {"key_id": info_b["key_id"], "session_secret": info_b["session_secret"],
               "control_token": hub.state["control_token"]}

    st, data = hub.status()
    assert st == 200 and data["ok"] is True and data["backend"] == hub.backend
    slist = data["sessions"]
    assert len(slist) >= 2
    for s in slist:
        assert "surface_id" in s and "session_id" in s and "live" in s
        assert "token" not in json.dumps(s) and "secret" not in json.dumps(s)
    # /status requires control auth.
    st, data, _ = http_request(hub.port, "POST", "/status", body=b"{}",
                               headers={"Content-Type": "application/json"})
    assert st == 401 and data["error"] == "auth_required"

    # Invalid requests never reach sessions.
    for bad_payload in (
        {"request_id": "", "target_version": 1, "action": "fill", "text": "x", "target": target_a},
        {"request_id": "r1", "target_version": 1, "action": "paste", "text": "x", "target": target_a},
        {"request_id": "r1", "target_version": 1, "action": "fill", "text": "   ", "target": target_a},
        {"request_id": "r1", "target_version": 1, "action": "fill", "text": "x"},
    ):
        st, data = hub.control(bad_payload, timeout=3)
        assert st == 400 and data["ok"] is False and data["code"] == "invalid_request", (st, data)
    st, data = hub.control({"request_id": "r1", "target_version": 1, "action": "fill",
                            "text": "x", "target": {}, "timeout_ms": 100}, timeout=3)
    assert st == 200 and data["ok"] is False and data["code"] == "invalid_target", (st, data)

    # Wrong target route -> failed definite, session receives nothing.
    for target_variant, expect_code in (
        ({**target_a, "surface_id": "wrong-surface"}, "target_mismatch"),
        ({**target_a, "session_id": "missing-session"}, "target_unavailable"),
        ({**target_a, "workspace_id": "wrong-workspace"}, "target_unavailable"),
    ):
        payload = {"request_id": uuid.uuid4().hex, "target_version": 1, "action": "fill",
                   "text": "must not arrive " + secrets.token_hex(8), "target": target_variant,
                   "timeout_ms": 150}
        st, data = hub.control(payload, timeout=3)
        assert st == 200 and data["ok"] is False and data["code"] == expect_code
        assert data["definite"] is True, (target_variant, data)
    st, polled = raw_poll(hub.port, creds_a, wait_ms=0)
    assert st == 200 and polled.get("next") is None, "wrong target delivered something"

    # Wrong result token/role cannot complete a pending request.
    rid = uuid.uuid4().hex
    payload = {"request_id": rid, "target_version": 2, "action": "fill",
               "text": "中文 payload\nline2", "target": target_a, "timeout_ms": 1000}
    box = {}

    def send_control():
        box["reply"] = signed_request(hub.port, "/request", payload, "control",
                                      hub.state["control_token"], timeout=6.0)
    t = threading.Thread(target=send_control)
    t.start()
    item = None
    # Poll with short retries until control request attaches pending.
    def get_item():
        nonlocal item
        st_, d_ = raw_poll(hub.port, creds_a, wait_ms=100)
        if st_ == 200 and d_ and d_.get("next"):
            item = d_["next"]
            return True
        return False
    wait_until(get_item, 3.0, msg="delivery to A")
    assert item["request_id"] == rid and item["action"] == "fill"
    assert item["text"] == "中文 payload\nline2"
    # Result from B cannot complete A's request.
    st, data = send_result(hub.port, creds_b, item)
    assert st == 200 and data.get("ok") is False, (st, data)
    # Wrong request_id from A cannot complete it.
    wrong = {"request_id": "other-id", "target_version": 2, "action": "fill",
             "ok": True, "status": "filled", "definite": True}
    st, data = signed_request(hub.port, "/result", wrong, "session",
                              creds_a["session_secret"], key_id=creds_a["key_id"])
    assert st == 400 and data["error"] == "request_mismatch"
    # Tampered result with wrong secret fails auth.
    st, data = signed_request(hub.port, "/result", _result_body(rid, 2, "fill"),
                              "session", "wrong-secret", key_id=creds_a["key_id"])
    assert st == 401 and data["error"] == "session_auth_failed"
    # Valid result completes with exact metadata.
    st, data = send_result(hub.port, creds_a, item)
    assert st == 200 and data["ok"] is True
    t.join(timeout=3)
    ctrl_status, ctrl_data = box["reply"]
    assert ctrl_status == 200 and ctrl_data["ok"] is True
    assert ctrl_data["status"] == "filled" and ctrl_data["request_id"] == rid
    assert ctrl_data["target_version"] == 2 and ctrl_data["action"] == "fill"
    # B received nothing.
    st, polled_b = raw_poll(hub.port, creds_b, wait_ms=0)
    assert st == 200 and polled_b.get("next") is None
    # Duplicate old result cannot complete a new request; valid new result does.
    rid2 = uuid.uuid4().hex
    late_box = {}

    def send_second():
        late_box["reply"] = signed_request(hub.port, "/request", {
            "request_id": rid2, "target_version": 3, "action": "submit",
            "text": "second", "target": target_a, "timeout_ms": 1000,
        }, "control", hub.state["control_token"], timeout=6.0)
    t2 = threading.Thread(target=send_second)
    t2.start()
    item2 = {}
    def get_item2():
        st_, d_ = raw_poll(hub.port, creds_a, wait_ms=100)
        if st_ == 200 and d_ and d_.get("next"):
            item2.update(d_["next"])
            return True
        return False
    wait_until(get_item2, 3.0, msg="second delivery")
    assert item2["request_id"] == rid2
    # Old result cannot complete the new pending request.
    st, data = send_result(hub.port, creds_a, item)
    assert st == 400 and data["error"] == "request_mismatch", (st, data)
    st, data = send_result(hub.port, creds_a, item2, status="submitted")
    assert st == 200 and data["ok"] is True
    t2.join(timeout=3)
    assert late_box["reply"][1]["ok"] is True and late_box["reply"][1]["status"] == "submitted"
    st, data = hub.status()
    assert st == 200
    for s in data["sessions"]:
        assert s["pending_request_id"] is None and s["pending_delivered"] is False

    # Non-cmux process stops registration (hub returns not_in_cmux; fixture exits without looping).
    events_path = hub.tmp / "noncmux-events.jsonl"
    env = dict(os.environ)
    env.pop("CMUX_SURFACE_ID", None)
    env.pop("CMUX_WORKSPACE_ID", None)
    proc = subprocess.run([
        sys.executable, str(AGENT), "--url", hub.url, "--protocol", "v2",
        "--bootstrap-token", hub.state["bootstrap_token"],
        "--sessions-dir", str(hub.sessions_dir),
        "--session-id", "noncmux-sess", "--surface-id", "noncmux-surf",
        "--events", str(events_path),
    ], cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=8)
    assert proc.returncode != 0
    lines = [json.loads(l) for l in events_path.read_text().splitlines() if l.strip()]
    failed = [l for l in lines if l.get("event") == "register_failed"]
    assert len(failed) == 1 and failed[0].get("error") == "not_in_cmux", lines
    assert not any(l.get("event") == "poll" for l in lines), "non-cmux session kept polling"


def test_timeout_lost_receipt_and_late_result(hub: HubProc) -> None:
    # Unpolled session: timeout before delivery -> definite failed target_timeout.
    agent_np, info_np, target_np = hub.register_no_poll_agent()
    creds_np = {"key_id": info_np["key_id"], "session_secret": info_np["session_secret"],
                "control_token": hub.state["control_token"]}
    t0 = time.monotonic()
    st, reply = hub.control({
        "request_id": "timeout-before", "target_version": 1, "action": "fill",
        "text": "never delivered", "target": target_np, "timeout_ms": 150,
    }, timeout=4)
    elapsed = time.monotonic() - t0
    assert st == 200 and reply["ok"] is False and reply["definite"] is True
    assert reply["code"] == "target_timeout", reply
    assert elapsed >= 0.1
    assert not any(e.get("event") == "delivered" for e in agent_np.events())

    # Delivered then no result: timeout -> unknown receipt_lost, no automatic resend.
    creds_poll = {"key_id": info_np["key_id"], "session_secret": info_np["session_secret"],
                  "control_token": hub.state["control_token"]}
    rid = "lost-receipt"
    box = {}

    def control_lost():
        box["reply"] = signed_request(hub.port, "/request", {
            "request_id": rid, "target_version": 4, "action": "submit",
            "text": "write once only", "target": target_np, "timeout_ms": 250,
        }, "control", hub.state["control_token"], timeout=5.0)
    t = threading.Thread(target=control_lost)
    t.start()
    item = {}

    def deliver_lost():
        st_, d_ = raw_poll(hub.port, creds_poll, wait_ms=100)
        if st_ == 200 and d_ and d_.get("next"):
            item.update(d_["next"])
            return True
        return False
    wait_until(deliver_lost, 3.0, msg="lost-receipt delivery")
    t.join(timeout=4.0)
    st, reply = box["reply"]
    assert st == 200 and reply["ok"] is False
    assert reply["status"] == "unknown" and reply["definite"] is False
    assert reply["code"] == "receipt_lost", reply
    assert reply["request_id"] == rid and reply["target_version"] == 4
    # Late result after timeout is discarded; text not replayed.
    st, data = send_result(hub.port, creds_poll, item, status="submitted")
    assert st == 200 and data.get("ok") is False and data.get("error") == "no_pending_request", (st, data)
    st, polled = raw_poll(hub.port, creds_poll, wait_ms=100)
    assert st == 200 and polled.get("next") is None
    # No frame in /status retains text.
    st, status_data = hub.status()
    blob = json.dumps(status_data)
    assert "write once only" not in blob and "never delivered" not in blob

    # Delayed old result arrives while a new request is waiting: ignored and cannot complete it.
    rid_old = "delayed-old"
    box_old = {}

    def control_old():
        box_old["reply"] = signed_request(hub.port, "/request", {
            "request_id": rid_old, "target_version": 5, "action": "fill",
            "text": "old", "target": target_np, "timeout_ms": 120,
        }, "control", hub.state["control_token"], timeout=5.0)
    t_old = threading.Thread(target=control_old)
    t_old.start()
    item_old = {}

    def deliver_old():
        st_, d_ = raw_poll(hub.port, creds_poll, wait_ms=80)
        if st_ == 200 and d_ and d_.get("next"):
            item_old.update(d_["next"])
            return True
        return False
    wait_until(deliver_old, 3.0, msg="old delivery")
    t_old.join(timeout=4.0)
    assert box_old["reply"][1]["status"] == "unknown"
    # New request completes normally first; then old duplicate arrives and is ignored.
    rid_new = "delayed-new"
    box_new = {}

    def control_new():
        box_new["reply"] = signed_request(hub.port, "/request", {
            "request_id": rid_new, "target_version": 6, "action": "submit",
            "text": "new", "target": target_np, "timeout_ms": 900,
        }, "control", hub.state["control_token"], timeout=5.0)
    t_new = threading.Thread(target=control_new)
    t_new.start()
    item_new = {}

    def deliver_new():
        st_, d_ = raw_poll(hub.port, creds_poll, wait_ms=80)
        if st_ == 200 and d_ and d_.get("next"):
            item_new.update(d_["next"])
            return True
        return False
    wait_until(deliver_new, 3.0, msg="new delivery")
    # Inject old late result while new request is pending: rejected as mismatch.
    st, data = send_result(hub.port, creds_poll, item_old, status="filled")
    assert st == 400 and data["error"] == "request_mismatch", (st, data)
    st, data = send_result(hub.port, creds_poll, item_new, status="submitted")
    assert st == 200 and data["ok"] is True
    t_new.join(timeout=3)
    assert box_new["reply"][1]["ok"] is True and box_new["reply"][1]["request_id"] == rid_new


def test_long_poll_and_old_client_compat(hub: HubProc) -> None:
    # State overrides for this hub use server_wait_max_ms=1200 (see caller).
    # 1) Long poll waits, but old client omitting wait_ms returns immediately.
    agent_wait, info_wait, target_wait = hub.register_no_poll_agent()
    creds_wait = {"key_id": info_wait["key_id"], "session_secret": info_wait["session_secret"],
                  "control_token": hub.state["control_token"]}
    t0 = time.monotonic()
    st, data = raw_poll(hub.port, creds_wait, wait_ms=300)
    elapsed = time.monotonic() - t0
    assert st == 200 and data["ok"] is True and data.get("next") is None
    assert 0.22 <= elapsed <= 1.2, f"long poll wait duration unexpected: {elapsed}"
    t0 = time.monotonic()
    st, data = signed_request(hub.port, "/poll", {}, "session",
                              creds_wait["session_secret"], key_id=creds_wait["key_id"])
    elapsed = time.monotonic() - t0
    assert st == 200 and data["ok"] is True and data.get("next") is None
    assert elapsed < 0.25, f"old client omitting wait_ms did not return immediately: {elapsed}"

    # 2) Duplicate concurrent long poll on the same session is rejected (409).
    result_box = {}

    def first_poll():
        result_box["first"] = raw_poll(hub.port, creds_wait, wait_ms=500)
    t = threading.Thread(target=first_poll)
    t.start()
    time.sleep(0.12)
    st, data = raw_poll(hub.port, creds_wait, wait_ms=100)
    assert st == 409 and data["error"] == "poll_in_progress", (st, data)
    t.join(timeout=3)
    assert result_box["first"][0] == 200

    # 3) Task arriving before wait is delivered exactly once on the later poll.
    agent_early = hub.spawn_agent(extra_args=["--start-poll-delay-ms", "500"])
    agent_early.wait_registered()
    target_early = {"session_id": agent_early.session_id,
                    "surface_id": agent_early.surface_id,
                    "workspace_id": agent_early.workspace_id}
    box = {}

    def early_control():
        box["reply"] = signed_request(hub.port, "/request", {
            "request_id": "early-1", "target_version": 1, "action": "fill",
            "text": "early before wait", "target": target_early, "timeout_ms": 2000,
        }, "control", hub.state["control_token"], timeout=6.0)
    t_early = threading.Thread(target=early_control)
    t_early.start()
    time.sleep(0.15)
    t_early.join(timeout=5.0)
    assert box["reply"][1]["ok"] is True and box["reply"][1]["request_id"] == "early-1", box
    delivered = [e for e in agent_early.events() if e.get("event") == "delivered"]
    assert len(delivered) == 1, delivered
    assert delivered[0]["text"] == "early before wait"
    time.sleep(0.2)
    assert len([e for e in agent_early.events() if e.get("event") == "delivered"]) == 1

    # 4) Ten waiting sessions: only the selected one wakes; latency stays low.
    waiters = []
    for i in range(10):
        a = hub.spawn_agent(extra_args=["--poll-wait-ms", "1200"])
        a.wait_registered()
        waiters.append(a)
    time.sleep(0.25)  # let all long polls enter wait
    chosen = waiters[4]
    target = {"session_id": chosen.session_id, "surface_id": chosen.surface_id,
              "workspace_id": chosen.workspace_id}
    t0 = time.monotonic()
    st, reply = signed_request(hub.port, "/request", {
        "request_id": "ten-1", "target_version": 9, "action": "submit",
        "text": "only chosen gets this", "target": target, "timeout_ms": 1500,
    }, "control", hub.state["control_token"], timeout=4.0)
    latency = (time.monotonic() - t0) * 1000.0
    assert st == 200 and reply["ok"] is True and reply["status"] == "submitted", reply
    assert latency < 500, f"selected waiter latency too high: {latency}ms"
    for i, a in enumerate(waiters):
        delivered = [e for e in a.events() if e.get("event") == "delivered"]
        if i == 4:
            assert len(delivered) == 1 and delivered[0]["text"] == "only chosen gets this", delivered
        else:
            assert len(delivered) == 0, f"non-selected session {i} received text"
            st_, d_ = hub.status()
            # ensure no old request text leaks into status
    st, data = hub.status()
    assert "only chosen gets this" not in json.dumps(data)


def test_session_cleanup_and_expiry(hub: HubProc) -> None:
    # hub started with session_expiry_ms=700, cleanup_interval_ms=100, server_wait_max_ms=150
    a = hub.spawn_agent(extra_args=["--poll-wait-ms", "100"])
    a.wait_registered()
    wait_until(lambda: len((hub.status()[1] or {}).get("sessions", [])) == 1, 2.0,
               msg="session registered")
    # Kill process without calling any API; cleanup must remove the record.
    a.proc.kill()
    a.proc.wait(timeout=2)
    wait_until(lambda: len((hub.status()[1] or {}).get("sessions", [])) == 0, 2.5,
               msg="dead session cleanup")
    # Alive process that stops polling expires after session_expiry_ms.
    b = hub.spawn_agent(extra_args=["--poll-wait-ms", "100", "--poll-count", "1"])
    b.wait_registered()
    wait_until(lambda: len((hub.status()[1] or {}).get("sessions", [])) == 1, 2.0,
               msg="second session registered")
    wait_until(lambda: len((hub.status()[1] or {}).get("sessions", [])) == 0, 3.0,
               msg="idle non-polling session expiry cleanup")
    assert b.proc.poll() is None, "fixture process should still be alive"


def test_drain_and_restart(hub: HubProc) -> None:
    agent, info, target = hub.register_no_poll_agent()
    creds = {"key_id": info["key_id"], "session_secret": info["session_secret"],
             "control_token": hub.state["control_token"]}

    # Case 1: undelivered request during drain settles definitely with hub_draining.
    box = {}

    def wait_request():
        box["reply"] = signed_request(hub.port, "/request", {
            "request_id": "drain-undelivered", "target_version": 1, "action": "fill",
            "text": "never delivered during drain", "target": target, "timeout_ms": 3000,
        }, "control", hub.state["control_token"], timeout=6.0)
    t = threading.Thread(target=wait_request)
    t.start()
    time.sleep(0.1)
    st, data = signed_request(hub.port, "/control/shutdown", {"drain_ms": 250}, "control",
                              hub.state["control_token"], timeout=3.0)
    assert st == 200 and data["ok"] is True and data["draining"] is True, (st, data)
    t.join(timeout=4.0)
    assert box["reply"][1]["ok"] is False and box["reply"][1]["code"] == "hub_draining", box
    wait_until(lambda: hub.proc.poll() is not None, 4.0, msg="hub exit after shutdown")
    old_pid = hub.proc.pid
    assert hub.proc.returncode == 0
    assert not (hub.tmp / "claude-receiver.json.runtime.json").exists()

    # Restart on same state/port: clean memory, old session creds invalid, no replay.
    hub.proc = None
    agent.proc.kill()
    agent.proc.wait(timeout=2)
    hub.start()
    assert hub.proc.pid != old_pid
    st, data = raw_poll(hub.port, creds, wait_ms=0)
    assert st == 401 and data["error"] == "unknown_session", (st, data)
    st, status_data = hub.status()
    assert st == 200 and status_data["sessions"] == []
    assert "never delivered during drain" not in json.dumps(status_data)

    # Case 2: delivered in-flight request settles during drain with real result.
    agent2, info2, target2 = hub.register_no_poll_agent()
    creds2 = {"key_id": info2["key_id"], "session_secret": info2["session_secret"],
              "control_token": hub.state["control_token"]}
    item = {}
    def deliver_drain():
        st_, d_ = raw_poll(hub.port, creds2, wait_ms=100)
        if st_ == 200 and d_ and d_.get("next"):
            item.update(d_["next"])
            return True
        return False
    box2 = {}
    def request_drain():
        box2["reply"] = signed_request(hub.port, "/request", {
            "request_id": "drain-delivered", "target_version": 2, "action": "submit",
            "text": "settle me", "target": target2, "timeout_ms": 2500,
        }, "control", hub.state["control_token"], timeout=6.0)
    t_req = threading.Thread(target=request_drain)
    t_req.start()
    wait_until(deliver_drain, 3.0, msg="deliver before drain")
    assert item["request_id"] == "drain-delivered"
    # Send result shortly after shutdown begins; drain window must settle it.
    def delayed_result():
        time.sleep(0.15)
        send_result(hub.port, creds2, item, status="submitted")
    t_res = threading.Thread(target=delayed_result)
    t_res.start()
    time.sleep(0.03)
    st, data = signed_request(hub.port, "/control/shutdown", {"drain_ms": 1200}, "control",
                              hub.state["control_token"], timeout=3.0)
    assert st == 200 and data["ok"] is True
    t_req.join(timeout=4.0)
    t_res.join(timeout=3.0)
    assert box2["reply"][1]["ok"] is True and box2["reply"][1]["status"] == "submitted", box2
    wait_until(lambda: hub.proc.poll() is not None, 4.0, msg="hub exit after settled drain")


def test_single_instance_lock_and_state_safety(hub_factory) -> None:
    # Create one hub object's state without starting it.
    h = hub_factory(start=False)
    try:
        # Competing start: second hub waits for the first and exits ALREADY_RUNNING.
        h.start()
        first_pid = h.proc.pid
        st, health, _ = send_health(h.port)
        assert st == 200 and health["pid"] == first_pid
        second = subprocess.run(h.hub_cmd() + ["--lock-wait-ms", "3000"], cwd=str(ROOT),
                                capture_output=True, text=True, timeout=10)
        assert second.returncode == 0, (second.returncode, second.stdout, second.stderr)
        assert "ALREADY_RUNNING" in second.stdout, second.stdout
        assert "pid=" in second.stdout and str(first_pid) in second.stdout
        st, health2, _ = send_health(h.port)
        assert st == 200 and health2["pid"] == first_pid

        # Unknown lock holder: refuse to bind/kill/spin; exit code 3 lock_held.
        lock_file = Path(str(h.state_file) + ".serve.lock")
        # Stop current hub cleanly first so we can hold the lock.
        h.stop()
        h.proc = None
        fd = os.open(lock_file, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            locked = subprocess.run(h.hub_cmd() + ["--lock-wait-ms", "250"], cwd=str(ROOT),
                                    capture_output=True, text=True, timeout=10)
            assert locked.returncode == 3, (locked.returncode, locked.stdout, locked.stderr)
            assert "lock_held" in locked.stderr, locked.stderr
            # Port was not bound by the refused process.
            try:
                send_health(h.port, timeout=0.2)
                raise AssertionError("port should not be bound while lock is held")
            except AssertionError:
                raise
            except Exception:
                pass
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)

        # Port occupied by an unknown listener: exit 2 port_in_use, listener untouched.
        dummy = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        dummy.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        dummy.bind(("127.0.0.1", h.port))
        dummy.listen(1)
        dummy.settimeout(0.2)
        try:
            blocked = subprocess.run(h.hub_cmd(), cwd=str(ROOT), capture_output=True,
                                     text=True, timeout=10)
            assert blocked.returncode == 2, (blocked.returncode, blocked.stderr)
            assert "port_in_use" in blocked.stderr, blocked.stderr
            assert dummy.fileno() >= 0
            try:
                dummy.accept()
                raise AssertionError("hub should not have connected to unknown listener")
            except socket.timeout:
                pass
        finally:
            dummy.close()

        # State corrupt: refuse, leave file bytes untouched (do not rotate/overwrite credentials).
        original = h.state_file.read_bytes()
        h.state_file.write_bytes(b"{broken json")
        os.chmod(h.state_file, 0o600)
        corrupt_bytes = h.state_file.read_bytes()
        corrupt = subprocess.run(h.hub_cmd(), cwd=str(ROOT), capture_output=True, text=True, timeout=8)
        assert corrupt.returncode == 2 and "state_corrupt" in corrupt.stderr, corrupt.stderr
        assert h.state_file.read_bytes() == corrupt_bytes
        # Insecure permissions: refuse, content untouched.
        os.chmod(h.state_file, 0o644)
        insecure = subprocess.run(h.hub_cmd(), cwd=str(ROOT), capture_output=True, text=True, timeout=8)
        assert insecure.returncode == 2 and "insecure_state_file" in insecure.stderr, insecure.stderr
        assert h.state_file.read_bytes() == corrupt_bytes
        os.chmod(h.state_file, 0o600)
        h.state_file.write_bytes(original)
        os.chmod(h.state_file, 0o600)

        # SIGTERM exits cleanly, removes runtime file, releases lock.
        h.start()
        pid = h.proc.pid
        h.proc.terminate()
        rc = h.proc.wait(timeout=5)
        assert rc == 0, f"SIGTERM exit code {rc}"
        assert not Path(str(h.state_file) + ".runtime.json").exists()
        h.proc = None
        # Lock is released: a fresh start succeeds.
        h.start()
        assert h.proc.pid != pid
    finally:
        h.cleanup()


def test_concurrent_setup_and_stale_state(hub_factory) -> None:
    h = hub_factory(start=False)
    try:
        state_file = h.tmp / "setup-race.json"
        plugin_a = h.tmp / "plugin-a"
        plugin_b = h.tmp / "plugin-b"
        cmd_base = [sys.executable, str(HUB_SCRIPT), "setup", "--state-file", str(state_file),
                    "--port", str(free_port()), "--claude-sessions-dir", str(h.sessions_dir)]
        p1 = subprocess.Popen(cmd_base + ["--plugin-dir", str(plugin_a)], cwd=str(ROOT),
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        p2 = subprocess.Popen(cmd_base + ["--plugin-dir", str(plugin_b)], cwd=str(ROOT),
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        out1, err1 = p1.communicate(timeout=15)
        out2, err2 = p2.communicate(timeout=15)
        assert p1.returncode == 0 and p2.returncode == 0, (err1, err2)
        state = read_json(state_file)
        assert state and state.get("protocol") == 2 and state.get("instance_id")
        assert (os.stat(state_file).st_mode & 0o077) == 0
        assert read_json(state_file) == state, "concurrent setup left invalid JSON"
        # Rendered plugin copies contain URL/bootstrap only, never the control token.
        for plugin in (plugin_a, plugin_b):
            js = (plugin / "hooks" / "receiver.js").read_text(encoding="utf-8")
            assert "__S2T_HUB_URL__" not in js and "__S2T_BOOTSTRAP_TOKEN__" not in js
            assert state["control_token"] not in js
            assert state["bootstrap_token"] in js
        # Corrupt state: setup refuses without explicit rotate instead of overwriting credentials.
        corrupt_path = h.tmp / "corrupt-state.json"
        corrupt_path.write_text("{bad", encoding="utf-8")
        os.chmod(corrupt_path, 0o600)
        before = corrupt_path.read_bytes()
        bad = subprocess.run([
            sys.executable, str(HUB_SCRIPT), "setup", "--state-file", str(corrupt_path),
            "--plugin-dir", str(h.tmp / "plugin-c"), "--skip-plugin",
        ], cwd=str(ROOT), capture_output=True, text=True, timeout=10)
        assert bad.returncode != 0 and "state_corrupt" in bad.stderr, bad.stderr
        assert corrupt_path.read_bytes() == before
    finally:
        h.cleanup()


def test_go_binary_metadata(go_binary: str) -> None:
    proc = subprocess.run([go_binary, "version"], capture_output=True, text=True, timeout=5)
    assert proc.returncode == 0
    info = json.loads(proc.stdout.strip().splitlines()[-1])
    assert info.get("ok") is True and info.get("backend") == "go" and info.get("protocol") == 2


def test_legacy_compat(hub: HubProc) -> None:
    # Legacy v1 short-poll client works alongside v2 signed clients only with explicit flag.
    old = hub.spawn_agent(protocol="legacy", extra_args=["--legacy-poll-interval-ms", "60"])
    old.wait_registered()
    target_old = {"session_id": old.session_id, "surface_id": old.surface_id,
                  "workspace_id": old.workspace_id}
    raw = json.dumps({"request_id": "legacy-1", "target_version": 1, "action": "fill",
                      "text": "legacy payload", "target": target_old, "timeout_ms": 800},
                     ensure_ascii=False).encode()
    st, data, _ = http_request(hub.port, "POST", "/request", body=raw, headers={
        "Content-Type": "application/json",
        "X-S2T-Control-Token": hub.state["control_token"],
    }, timeout=4.0)
    assert st == 200 and data["ok"] is True and data["request_id"] == "legacy-1", (st, data)
    delivered = old.wait_event("delivered", 1, timeout=3.0)
    assert delivered[0]["text"] == "legacy payload"
    # Wrong legacy control token rejected.
    st, data, _ = http_request(hub.port, "POST", "/request", body=raw, headers={
        "Content-Type": "application/json", "X-S2T-Control-Token": "wrong",
    })
    assert st == 401 and data["error"] == "control_auth_failed"
    # New v2 client also works on the same legacy-compat hub.
    new = hub.spawn_agent()
    new.wait_registered()
    target_new = {"session_id": new.session_id, "surface_id": new.surface_id,
                  "workspace_id": new.workspace_id}
    st, reply = signed_request(hub.port, "/request", {
        "request_id": "v2-mixed", "target_version": 2, "action": "submit",
        "text": "v2 payload", "target": target_new, "timeout_ms": 1500,
    }, "control", hub.state["control_token"], timeout=4.0)
    assert st == 200 and reply["ok"] is True and reply["request_id"] == "v2-mixed"
    delivered_new = new.wait_event("delivered", 1, timeout=3.0)
    assert delivered_new[0]["text"] == "v2 payload"


def run_backend(backend: str, binary: str | None) -> list[str]:
    passed = []
    hubs: list[HubProc] = []

    def make(**kwargs) -> HubProc:
        hub = HubProc(backend, binary, **kwargs)
        hubs.append(hub)
        return hub

    try:
        hub = make()
        for name, fn in (
            ("health_and_auth", test_health_and_auth),
            ("identity_routing_and_receipts", test_identity_routing_and_receipts),
            ("timeout_lost_receipt_and_late_result", test_timeout_lost_receipt_and_late_result),
        ):
            fn(hub)
            passed.append(name)
        hub.stop()

        hub_cleanup = make(overrides={"session_expiry_ms": 700, "cleanup_interval_ms": 100,
                                      "server_wait_max_ms": 150})
        test_session_cleanup_and_expiry(hub_cleanup)
        passed.append("session_cleanup_and_expiry")
        hub_cleanup.stop()

        hub_long = make(overrides={"server_wait_max_ms": 1200, "session_expiry_ms": 5000})
        test_long_poll_and_old_client_compat(hub_long)
        passed.append("long_poll_and_old_client_compat")
        hub_long.stop()

        hub_drain = make()
        test_drain_and_restart(hub_drain)
        passed.append("drain_and_restart")
        hub_drain.cleanup()

        test_single_instance_lock_and_state_safety(make)
        passed.append("single_instance_lock_and_state_safety")

        test_concurrent_setup_and_stale_state(make)
        passed.append("concurrent_setup_and_stale_state")

        if backend == "go" and binary:
            test_go_binary_metadata(binary)
            passed.append("go_binary_metadata")

        hub_legacy = make(legacy_compat=True)
        test_legacy_compat(hub_legacy)
        passed.append("legacy_compat")
        hub_legacy.stop()
    finally:
        for hub in hubs:
            try:
                hub.cleanup()
            except Exception:
                pass
    return passed


def build_go_binary(build_dir: Path) -> str | None:
    if not shutil.which("go"):
        return None
    out = build_dir / "s2t-receiver-hub"
    proc = subprocess.run(["go", "build", "-o", str(out), "."], cwd=str(ROOT / "receiver"),
                          capture_output=True, text=True, timeout=120)
    if proc.returncode != 0:
        raise RuntimeError(f"go build failed: {proc.stderr}")
    return str(out)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--backends", nargs="+", default=["python", "go"])
    parser.add_argument("--go-binary", default=os.environ.get("S2T_GO_BIN"))
    args = parser.parse_args(argv)
    build_dir = Path(tempfile.mkdtemp(prefix="s2t-go-build-"))
    go_binary = args.go_binary
    try:
        if "go" in args.backends:
            if not go_binary:
                go_binary = build_go_binary(build_dir)
            if not go_binary:
                if args.backends == ["go"]:
                    print("SKIP go: go toolchain not installed")
                    return 0
                print("SKIP go backend: go toolchain not installed")
                args.backends = [b for b in args.backends if b != "go"]
        failed = False
        for backend in args.backends:
            try:
                passed = run_backend(backend, go_binary if backend == "go" else None)
                print(f"PASS hub contract ({backend}): {', '.join(passed)}")
            except Exception as exc:
                failed = True
                import traceback
                traceback.print_exc()
                print(f"FAIL hub contract ({backend}): {exc}")
        return 1 if failed else 0
    finally:
        shutil.rmtree(build_dir, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
