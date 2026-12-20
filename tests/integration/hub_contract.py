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
import shlex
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
            "--template-version", hub.state.get("plugin_template_version", "0.4.1"),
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
        env.pop("CMUX_TUI_TERMINAL_ID", None)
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


class AgentExt:
    """Real OS process fixture for the Pi/OMP extension registration protocol.

    The fixture script is copied to a temporary executable named exactly ``pi``
    or ``omp`` so lsof + ps see the claimed agent process; it exposes manual
    JSON-line commands to drive register/poll/result/replace/revoke scenarios.
    """

    def __init__(self, hub: "HubProc", agent: str, *, session_id: str,
                 surface_id: str, workspace_id: str, client_version: str,
                 extension_version: str, instance_id: str, secret: str | None,
                 env_extra: dict | None):
        self.hub = hub
        self.agent = agent
        self.session_id = session_id
        self.surface_id = surface_id
        self.workspace_id = workspace_id
        self.client_version = client_version
        self.extension_version = extension_version
        self.instance_id = instance_id
        self.secret = secret if secret is not None else hub.state.get("agent_secrets", {}).get(agent, "")
        self._lock = threading.Lock()
        self._cmd_id = 0
        self._replies: dict[int, dict] = {}
        self._cond = threading.Condition()
        self._closed = False
        fixture = ROOT / "tests" / "fixtures" / "agent_session.py"
        bin_dir = hub.tmp / f"bin-{agent}-{uuid.uuid4().hex[:6]}"
        bin_dir.mkdir(mode=0o700, parents=True)
        self.exec_path = bin_dir / agent
        shutil.copy2(fixture, self.exec_path)
        os.chmod(self.exec_path, 0o755)
        env = dict(os.environ)
        env.pop("CMUX_TUI_TERMINAL_ID", None)
        env["CMUX_SURFACE_ID"] = surface_id
        env["CMUX_WORKSPACE_ID"] = workspace_id
        env["S2T_AGENT_SECRET"] = self.secret
        env.update(env_extra or {})
        self.proc = subprocess.Popen([
            str(self.exec_path),
            "--url", hub.url,
            "--agent", agent,
            "--client-version", client_version,
            "--extension-version", extension_version,
            "--instance-id", instance_id,
        ], cwd=str(ROOT), env=env,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1)
        self._reader = threading.Thread(target=self._read_loop, daemon=True)
        self._reader.start()
        ready = self._next_reply(timeout=5.0)
        if not ready or not ready.get("ready"):
            err = ""
            if self.proc.poll() is not None:
                err = self.proc.stderr.read() if self.proc.stderr else ""
            raise AssertionError(f"agent fixture {agent} did not start: {ready!r} {err}")

    def _read_loop(self) -> None:
        assert self.proc.stdout is not None
        for line in self.proc.stdout:
            if not line.strip():
                continue
            try:
                obj = json.loads(line)
            except Exception:
                continue
            with self._cond:
                cid = obj.get("cmd_id")
                if cid is None:
                    self._replies[0] = obj
                else:
                    self._replies[cid] = obj
                self._cond.notify_all()

    def _next_reply(self, timeout: float = 8.0) -> dict | None:
        with self._cond:
            deadline = time.monotonic() + timeout
            while 0 not in self._replies:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    if self.proc.poll() is not None:
                        return None
                    raise AssertionError(f"agent fixture {self.agent} reply timeout")
                self._cond.wait(remaining)
            return self._replies.pop(0)

    def command(self, cmd: str, timeout: float = 8.0, **fields) -> dict:
        with self._lock:
            self._cmd_id += 1
            cid = self._cmd_id
            payload = {"cmd": cmd, "cmd_id": cid, **fields}
            assert self.proc.stdin is not None
            self.proc.stdin.write(json.dumps(payload, ensure_ascii=False) + "\n")
            self.proc.stdin.flush()
        with self._cond:
            deadline = time.monotonic() + timeout
            while cid not in self._replies:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise AssertionError(f"agent fixture {self.agent} command {cmd} timeout")
                self._cond.wait(remaining)
            reply = self._replies.pop(cid)
        return reply

    def register(self, *, secret: str | None = None, agent: str | None = None,
                 session_id: str | None = None, instance_id: str | None = None,
                 client_version: str | None = None,
                 extension_version: str | None = None,
                 protocol_version: str | None = None,
                 capabilities: dict | None = None,
                 surface_id: str | None = None,
                 workspace_id: str | None = None,
                 timeout: float = 8.0) -> dict:
        fields = {
            "session_id": session_id if session_id is not None else self.session_id,
            "instance_id": instance_id if instance_id is not None else self.instance_id,
            "client_version": client_version if client_version is not None else self.client_version,
            "extension_version": extension_version if extension_version is not None else self.extension_version,
        }
        if secret is not None:
            fields["secret"] = secret
        if agent is not None:
            fields["agent"] = agent
        if protocol_version is not None:
            fields["protocol_version"] = protocol_version
        if capabilities is not None:
            fields["capabilities"] = capabilities
        if surface_id is not None:
            fields["surface_id"] = surface_id
        if workspace_id is not None:
            fields["workspace_id"] = workspace_id
        reply = self.command("register", timeout=timeout, **fields)
        if reply.get("status") == 200 and (reply.get("data") or {}).get("ok"):
            if instance_id is not None:
                self.instance_id = instance_id
            if session_id is not None:
                self.session_id = session_id
        return reply

    def poll(self, wait_ms: int = 0, *, creds: dict | None = None,
             timeout: float | None = None) -> dict:
        fields = {"wait_ms": wait_ms}
        if creds is not None:
            fields["creds"] = creds
        return self.command("poll", timeout=timeout or (wait_ms / 1000.0 + 8.0), **fields)

    def result(self, item: dict | None = None, **kwargs) -> dict:
        fields = {"item": item or {}}
        fields.update(kwargs)
        return self.command("result", **fields)

    def signed(self, path: str, body: dict, *, role: str, secret: str,
               agent: str = "", key_id: str = "", nonce: str | None = None,
               ts: str | None = None, timeout: float = 8.0) -> dict:
        fields = {"path": path, "body": body, "role": role, "secret": secret,
                  "agent": agent, "key_id": key_id}
        if nonce is not None:
            fields["nonce"] = nonce
        if ts is not None:
            fields["ts"] = ts
        return self.command("signed", timeout=timeout, **fields)

    def info(self) -> dict:
        return self.command("info")

    def stop(self) -> None:
        if self._closed:
            return
        self._closed = True
        try:
            if self.proc.poll() is None:
                self.proc.terminate()
                try:
                    self.proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    self.proc.kill()
                    self.proc.wait(timeout=2)
        except Exception:
            try:
                self.proc.kill()
            except Exception:
                pass
        for stream in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
            try:
                if stream:
                    stream.close()
            except Exception:
                pass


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
        self.agent_exts: list[AgentExt] = []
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
        if self.backend == "go" and "agent_secrets" not in overrides:
            overrides = {**overrides, "agent_secrets": {
                "pi": "pi-contract-secret-" + secrets.token_hex(8),
                "omp": "omp-contract-secret-" + secrets.token_hex(8),
            }}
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

    def spawn_agent_ext(self, agent: str, *,
                        session_id: str | None = None,
                        surface_id: str | None = None,
                        workspace_id: str | None = None,
                        client_version: str | None = None,
                        extension_version: str = "1.2.0",
                        instance_id: str | None = None,
                        secret: str | None = None,
                        env_extra: dict | None = None) -> "AgentExt":
        ext = AgentExt(
            self, agent,
            session_id=session_id or f"native-{uuid.uuid4().hex[:8]}",
            surface_id=surface_id or f"surf-{uuid.uuid4().hex[:8]}",
            workspace_id=workspace_id or f"ws-{uuid.uuid4().hex[:8]}",
            client_version=client_version or ("0.73.1" if agent == "pi" else "19.7.0"),
            extension_version=extension_version,
            instance_id=instance_id or f"inst-{uuid.uuid4().hex[:8]}",
            secret=secret,
            env_extra=env_extra or {},
        )
        self.agent_exts.append(ext)
        return ext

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
        for ext in self.agent_exts:
            try:
                ext.stop()
            except Exception:
                pass
        self.agent_exts = []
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



# ---------- tmux target contract helpers ----------
def find_tmux_binary() -> str | None:
    for candidate in (os.environ.get("S2T_TMUX_BIN"), shutil.which("tmux"),
                      "/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"):
        if candidate and os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


class TmuxServer:
    """Isolated real tmux server on a private socket for contract tests."""
    def __init__(self, binary: str, prefix: str = "s2t-tmux-ct"):
        self.binary = binary
        self.dir = Path(tempfile.mkdtemp(prefix=prefix, dir="/tmp"))
        os.chmod(self.dir, 0o700)
        self.socket = str(self.dir / "sock")
        self.started = False

    def run(self, args: list[str], check: bool = True, timeout: float = 5.0):
        proc = subprocess.run([self.binary, "-S", self.socket, "-f", "/dev/null", *args],
                              capture_output=True, text=True, timeout=timeout)
        if check and proc.returncode != 0:
            raise AssertionError(f"tmux {args} failed: {proc.stderr} {proc.stdout}")
        return proc

    def start(self) -> None:
        self.run(["new-session", "-d", "-s", "base", "-x", "100", "-y", "30", "sleep 600"])
        self.started = True

    def start_command(self, name: str, argv: list[str], extra_env: dict | None = None) -> str:
        assigns = ""
        if extra_env:
            assigns = " ".join(f"{k}={shlex.quote(str(v))}" for k, v in extra_env.items()) + " "
        command = assigns + "exec " + shlex.join(argv)
        self.run(["new-session", "-d", "-s", name, "-x", "140", "-y", "30", command])
        return self.pane_for_session(name)

    def start_shell(self, name: str) -> str:
        self.run(["new-session", "-d", "-s", name, "-x", "140", "-y", "30",
                  "exec bash --norc -i"])
        return self.pane_for_session(name)

    def pane_for_session(self, name: str) -> str:
        out = self.run(["list-panes", "-t", name, "-F", "#{pane_id}"]).stdout.strip()
        assert out, "no pane for session"
        return out.splitlines()[0].strip()

    def pane_info(self, pane: str) -> dict:
        out = self.run(["display-message", "-p", "-t", pane,
                        "#{pane_id}\t#{pane_tty}\t#{session_id}\t#{window_id}\t#{pane_pid}"]).stdout.strip()
        cols = out.split("\t")
        return {"pane_id": cols[0], "pane_tty": cols[1], "session_id": cols[2],
                "window_id": cols[3], "pane_pid": int(cols[4])}

    def send_line(self, pane: str, line: str) -> None:
        self.run(["send-keys", "-t", pane, "-l", line])
        self.run(["send-keys", "-t", pane, "Enter"])

    def wait_text(self, pane: str, needle: str, timeout: float = 4.0) -> str:
        box = {}

        def check():
            out = self.run(["capture-pane", "-p", "-t", pane], check=False).stdout
            if needle in out:
                box["out"] = out
                return True
            return False
        wait_until(check, timeout, msg=f"pane text {needle!r}")
        return box.get("out", "")

    def pane_agent_running(self, pane: str, needle: str) -> None:
        self.wait_text(pane, needle, timeout=4.0)

    def server_pid(self) -> int:
        out = self.run(["display-message", "-p", "#{pid}"]).stdout.strip()
        return int(out.splitlines()[0])

    def server_start(self) -> str:
        env = {**os.environ, "LC_ALL": "C", "LC_TIME": "C", "LANG": "C"}
        proc = subprocess.run(["/bin/ps", "-o", "lstart=", "-p", str(self.server_pid())],
                              capture_output=True, text=True, timeout=3, env=env)
        return " ".join(proc.stdout.split())

    def kill_pane(self, pane: str) -> None:
        self.run(["kill-pane", "-t", pane], check=False)

    def cleanup(self) -> None:
        if self.started:
            try:
                self.run(["kill-server"], check=False, timeout=3.0)
            except Exception:
                pass
        shutil.rmtree(self.dir, ignore_errors=True)


class TmuxAgent:
    """Fake Claude session process running inside a real tmux pane."""
    def __init__(self, hub: "HubProc", session_id: str, *, location_json: str | None = None):
        self.hub = hub
        self.session_id = session_id
        tag = uuid.uuid4().hex[:8]
        self.events_path = hub.tmp / f"tmux-events-{tag}.jsonl"
        self.info_path = hub.tmp / f"tmux-info-{tag}.json"
        self.argv = [
            sys.executable, str(AGENT),
            "--url", hub.url,
            "--protocol", "v2",
            "--bootstrap-token", hub.state["bootstrap_token"],
            "--template-version", hub.state.get("plugin_template_version", "0.4.1"),
            "--sessions-dir", str(hub.sessions_dir),
            "--session-id", session_id,
            "--surface-id", "tmux-dummy-surface",
            "--tmux-location",
            "--events", str(self.events_path),
            "--info-file", str(self.info_path),
        ]
        if location_json is not None:
            self.argv += ["--tmux-location-json", location_json]
        self.proc: subprocess.Popen | None = None

    def command_line(self) -> str:
        return shlex.join(self.argv)

    def wait_result(self, timeout: float = 6.0) -> dict:
        box = {}

        def check():
            info = read_json(self.info_path)
            if info:
                box["info"] = info
                return True
            if self.events_path.exists():
                for line in self.events_path.read_text(encoding="utf-8").splitlines():
                    if not line.strip():
                        continue
                    ev = json.loads(line)
                    if ev.get("event") == "register_failed":
                        box["failed"] = ev
                        return True
            return False
        wait_until(check, timeout, msg=f"tmux agent {self.session_id} registration")
        return box

    def info(self, timeout: float = 6.0) -> dict:
        res = self.wait_result(timeout)
        assert "info" in res, f"tmux agent failed to register: {res}"
        return res["info"]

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

    def delivered(self) -> list[dict]:
        return [e for e in self.events() if e.get("event") == "delivered"]


def tmux_target_for(session: dict, **overrides) -> dict:
    target = {
        "session_id": session["session_id"],
        "agent": session.get("agent") or "claude",
        "generation": session.get("generation"),
        "location": dict(session.get("location") or {}),
        "source": "tmux",
    }
    target.update(overrides)
    return target


def tmux_request(hub: "HubProc", target: dict, *, text: str, action: str = "fill",
                 timeout_ms: int = 2500, request_id: str | None = None):
    rid = request_id or uuid.uuid4().hex
    return signed_request(hub.port, "/request", {
        "request_id": rid, "target_version": 1, "action": action,
        "text": text, "target": target, "timeout_ms": timeout_ms,
    }, "control", hub.state["control_token"], timeout=timeout_ms / 1000.0 + 5.0), rid


def tmux_control_async(hub: "HubProc", target: dict, *, text: str,
                       action: str = "fill", timeout_ms: int = 2500,
                       request_id: str | None = None):
    rid = request_id or uuid.uuid4().hex
    box: dict = {}

    def worker():
        try:
            box["reply"] = signed_request(hub.port, "/request", {
                "request_id": rid, "target_version": 1, "action": action,
                "text": text, "target": target, "timeout_ms": timeout_ms,
            }, "control", hub.state["control_token"], timeout=timeout_ms / 1000.0 + 5.0)
        except Exception as exc:
            box["error"] = str(exc)
    thread = threading.Thread(target=worker, daemon=True)
    thread.start()
    return thread, box, rid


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
    assert info.get("template_version") == "0.4.1", info
    assert info.get("agent_extension_version") == "1.2.0", info



class TmuxExt:
    """Fake Pi/OMP extension executable running inside a real tmux pane."""
    def __init__(self, hub: "HubProc", agent: str, session_id: str, instance_id: str):
        self.hub = hub
        self.agent = agent
        self.session_id = session_id
        tag = uuid.uuid4().hex[:8]
        self.events_path = hub.tmp / f"tmux-{agent}-events-{tag}.jsonl"
        self.info_path = hub.tmp / f"tmux-{agent}-info-{tag}.json"
        bindir = hub.tmp / f"tmuxbin-{agent}-{tag}"
        bindir.mkdir(mode=0o700)
        self.exec_path = bindir / agent
        shutil.copyfile(ROOT / "tests" / "fixtures" / "agent_tmux_session.py", self.exec_path)
        os.chmod(self.exec_path, 0o755)
        secret = hub.state.get("agent_secrets", {}).get(agent, "")
        self.argv = [
            str(self.exec_path),
            "--url", hub.url,
            "--agent", agent,
            "--session-id", session_id,
            "--instance-id", instance_id,
            "--extension-version", hub.state.get("agent_extension_version", "1.2.0"),
            "--events", str(self.events_path),
            "--info-file", str(self.info_path),
            "--result-delay-ms", "250",
        ]
        self.env = {"S2T_AGENT_SECRET": secret}

    def wait_info(self, timeout: float = 8.0) -> dict:
        wait_until(lambda: self.info_path.is_file(), timeout, msg=f"{self.agent} tmux ext info")
        data = read_json(self.info_path)
        assert data, f"{self.agent} info empty"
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
        return wait_until(check, timeout, msg=f"{self.agent} tmux event {name} x{count}")


def test_tmux_multi_agent(hub: HubProc) -> None:
    tmux_bin = find_tmux_binary()
    if not tmux_bin:
        print("SKIP tmux multi-agent contract tests (tmux not installed)")
        return
    st, health, _ = send_health(hub.port)
    assert st == 200 and "tmux_v1" in (health.get("capabilities") or []), health
    assert "multi_agent_v1" in (health.get("capabilities") or []), health
    server = TmuxServer(tmux_bin, prefix="s2t-agent-tmux-")
    try:
        server.start()
        pi = TmuxExt(hub, "pi", "tmux-shared-session", "inst-pi-tmux")
        omp = TmuxExt(hub, "omp", "tmux-shared-session", "inst-omp-tmux")
        pane_pi = server.start_command("pi-sess", pi.argv, extra_env=pi.env)
        pane_omp = server.start_command("omp-sess", omp.argv, extra_env=omp.env)
        server.run(["rename-window", "-t", pane_pi, "same-name"])
        server.run(["rename-window", "-t", pane_omp, "same-name"])
        pi_info = pi.wait_info()
        omp_info = omp.wait_info()
        box = {}
        def live_rows():
            st_, data_ = hub.status()
            if st_ != 200 or not data_:
                return False
            rows = [s for s in data_.get("sessions", []) if s.get("session_id") == "tmux-shared-session"]
            if len(rows) >= 2 and all(r.get("live") for r in rows):
                box["rows"] = rows
                return True
            return False
        wait_until(live_rows, 6.0, msg="tmux pi/omp sessions live")
        rows = box["rows"]
        pi_row = next(r for r in rows if r.get("agent") == "pi")
        omp_row = next(r for r in rows if r.get("agent") == "omp")
        assert pi_row["location"]["pane_id"] == pane_pi, (pi_row, pane_pi)
        assert omp_row["location"]["pane_id"] == pane_omp, (omp_row, pane_omp)
        assert pi_row["location"]["socket"] == omp_row["location"]["socket"]
        assert pi_row["generation"] != omp_row["generation"]
        assert sorted(pi_row.get("actions") or []) == ["fill", "submit"], pi_row
        assert pi_row.get("capability_reason") in (None, ""), pi_row
        pi_target = {"session_id": "tmux-shared-session", "agent": "pi",
                     "generation": pi_row["generation"], "location": pi_row["location"]}
        omp_target = {"session_id": "tmux-shared-session", "agent": "omp",
                      "generation": omp_row["generation"], "location": omp_row["location"]}
        variants = [
            ({**pi_target, "location": omp_row["location"]}, "target_mismatch"),
            ({**pi_target, "agent": "omp"}, "target_mismatch"),
            ({**pi_target, "generation": omp_row["generation"]}, "target_mismatch"),
            ({k: v for k, v in pi_target.items() if k != "generation"}, "target_mismatch"),
        ]
        for i, (target, code) in enumerate(variants):
            st, reply = signed_request(hub.port, "/request", {
                "request_id": f"tmux-wrong-{i}", "target_version": 1, "action": "fill",
                "text": f"must-not-arrive-{i}", "target": target, "timeout_ms": 120,
            }, "control", hub.state["control_token"], timeout=4.0)
            assert st == 200 and reply.get("ok") is False and reply.get("code") == code, (i, reply)
        assert not [e for e in pi.events() if e.get("event") == "delivered"]
        assert not [e for e in omp.events() if e.get("event") == "delivered"]
        pi_req = {}
        def send_pi():
            pi_req["reply"] = signed_request(hub.port, "/request", {
                "request_id": "tmux-pi-fill", "target_version": 11, "action": "fill",
                "text": "pi fill payload", "target": pi_target, "timeout_ms": 2500,
            }, "control", hub.state["control_token"], timeout=6.0)
        t_pi = threading.Thread(target=send_pi, daemon=True)
        t_pi.start()
        pi_del = pi.wait_event("delivered", 1, timeout=4.0)
        assert pi_del[0]["text"] == "pi fill payload" and pi_del[0]["request_id"] == "tmux-pi-fill", pi_del
        assert not [e for e in omp.events() if e.get("event") == "delivered"]
        st, cross = signed_request(hub.port, "/result", {
            "request_id": "tmux-pi-fill", "target_version": 11, "action": "fill",
            "ok": True, "status": "filled", "definite": True,
        }, "session", omp_info["session_secret"], key_id=omp_info["key_id"], timeout=2.0)
        assert st == 200 and cross.get("ok") is False, (st, cross)
        t_pi.join(timeout=4.0)
        assert t_pi.is_alive() is False
        st, reply = pi_req.get("reply", (0, None))
        assert st == 200 and reply.get("ok") is True and reply.get("status") == "filled", (st, reply)
        assert len([e for e in pi.events() if e.get("event") == "delivered"]) == 1
        omp_req = {}
        def send_omp():
            omp_req["reply"] = signed_request(hub.port, "/request", {
                "request_id": "tmux-omp-submit", "target_version": 12, "action": "submit",
                "text": "omp submit payload", "target": omp_target, "timeout_ms": 2500,
            }, "control", hub.state["control_token"], timeout=6.0)
        t_omp = threading.Thread(target=send_omp, daemon=True)
        t_omp.start()
        omp_del = omp.wait_event("delivered", 1, timeout=4.0)
        assert omp_del[0]["text"] == "omp submit payload" and omp_del[0]["request_id"] == "tmux-omp-submit"
        t_omp.join(timeout=4.0)
        st, reply = omp_req.get("reply", (0, None))
        assert st == 200 and reply.get("ok") is True and reply.get("status") == "submitted", (st, reply)
        assert len([e for e in pi.events() if e.get("event") == "delivered"]) == 1
        assert len([e for e in omp.events() if e.get("event") == "delivered"]) == 1
    finally:
        try:
            server.cleanup()
        except Exception:
            pass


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



def _poll_until_item(ext: AgentExt, timeout: float = 4.0) -> dict:
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        reply = ext.poll(wait_ms=100)
        last = reply
        data = reply.get("data") or {}
        if reply.get("status") == 200 and data.get("next"):
            return data["next"]
    raise AssertionError(f"agent {ext.agent} did not receive item: {last}")


def test_multi_agent_capabilities_and_isolation(hub: HubProc, go_binary: str) -> None:
    # Health advertises multi-agent only on the Go backend, without secret fields.
    st, health, _ = send_health(hub.port)
    assert st == 200 and health["ok"] is True
    assert "multi_agent_v1" in health.get("capabilities", []), health
    blob = json.dumps(health)
    for secret in hub.state.get("agent_secrets", {}).values():
        assert secret not in blob, "agent install secret leaked in /health"
    assert hub.state["control_token"] not in blob and hub.state["bootstrap_token"] not in blob

    # Fixture processes named pi/omp are identified through lsof + ps + env.
    pi_secret = hub.state["agent_secrets"]["pi"]
    omp_secret = hub.state["agent_secrets"]["omp"]
    pi = hub.spawn_agent_ext("pi", session_id="shared-native", surface_id="surf-pi",
                             workspace_id="shared-ws")
    omp = hub.spawn_agent_ext("omp", session_id="shared-native", surface_id="surf-omp",
                              workspace_id="shared-ws")
    # Wrong secret / cross-agent secret / missing required fields never register.
    bad = pi.register(secret="wrong-secret")
    assert bad["status"] == 401 and bad["data"]["error"] == "agent_auth_failed", bad
    cross = pi.register(agent="omp", secret=pi_secret)
    assert cross["status"] == 401 and cross["data"]["error"] == "agent_auth_failed", cross
    bad_body = pi.signed("/agents/register", {"session_id": "x"}, role="agent", secret=pi_secret, agent="pi")
    assert bad_body["status"] == 400 and bad_body["data"]["error"] == "invalid_request", bad_body
    invalid_agent = pi.signed("/agents/register", {}, role="agent", secret=pi_secret, agent="claude")
    assert invalid_agent["status"] == 400 and invalid_agent["data"]["error"] == "invalid_agent", invalid_agent
    # Replay of an agent-signed request is rejected after the first use.
    nonce = secrets.token_hex(16)
    ts = str(now_ms())
    replay_body = {"session_id": "replay-session", "instance_id": "replay-inst",
                   "client_version": "0.73.1", "extension_version": "1.2.0",
                   "protocol_version": "2", "capabilities": {"fill": True}}
    first = pi.signed("/agents/register", replay_body, role="agent", secret=pi_secret,
                      agent="pi", nonce=nonce, ts=ts)
    assert first["status"] == 200 and first["data"]["ok"] is True, first
    second = pi.signed("/agents/register", replay_body, role="agent", secret=pi_secret,
                       agent="pi", nonce=nonce, ts=ts)
    assert second["status"] == 401 and second["data"]["error"] == "replay_detected", second
    # Process-title-setting clients (Pi/OMP) hide their env from ps; the signed
    # extension surface/workspace is accepted only when ps cannot observe env,
    # and any mismatch against ps-observed env is rejected without replacing the
    # live session.
    mismatch = pi.register(surface_id="spoofed-surface", workspace_id="shared-ws")
    assert mismatch["status"] == 403 and mismatch["data"]["error"] == "identity_mismatch", mismatch
    hidden_env = hub.spawn_agent_ext(
        "pi", session_id="hidden-env-session", surface_id="ignored",
        workspace_id="ignored",
        env_extra={"CMUX_SURFACE_ID": "", "CMUX_WORKSPACE_ID": ""})
    no_identity = hidden_env.register()
    assert no_identity["status"] == 403 and no_identity["data"]["error"] == "not_in_cmux", no_identity
    bad_identity = hidden_env.register(surface_id="bad surface", workspace_id="ws-hidden")
    assert bad_identity["status"] == 400 and bad_identity["data"]["error"] == "invalid_request", bad_identity
    hidden_ok = hidden_env.register(surface_id="surf-hidden", workspace_id="ws-hidden")
    assert hidden_ok["status"] == 200 and hidden_ok["data"]["ok"] is True, hidden_ok
    hidden_generation = hidden_ok["data"]["generation"]
    st_hidden, status_hidden = hub.status()
    assert st_hidden == 200 and status_hidden["ok"] is True, (st_hidden, status_hidden)
    hidden_rows = [s for s in status_hidden["sessions"] if s.get("session_id") == "hidden-env-session"]
    assert len(hidden_rows) == 1 and hidden_rows[0]["surface_id"] == "surf-hidden" \
        and hidden_rows[0]["workspace_id"] == "ws-hidden", hidden_rows
    hidden_req_box = {}
    def hidden_request():
        hidden_req_box["reply"] = signed_request(hub.port, "/request", {
            "request_id": "hidden-env-fill", "target_version": 1, "action": "fill",
            "text": "hidden env identity route", "target": {
                "session_id": "hidden-env-session", "surface_id": "surf-hidden",
                "workspace_id": "ws-hidden", "agent": "pi",
                "generation": hidden_generation,
            }, "timeout_ms": 1500,
        }, "control", hub.state["control_token"], timeout=5.0)
    th_hidden = threading.Thread(target=hidden_request)
    th_hidden.start()
    hidden_item = _poll_until_item(hidden_env)
    assert hidden_item["request_id"] == "hidden-env-fill" and hidden_item["text"] == "hidden env identity route", hidden_item
    hidden_env.result(hidden_item, ok=True, status="filled", definite=True)
    th_hidden.join(timeout=4.0)
    assert hidden_req_box["reply"][1]["ok"] is True and hidden_req_box["reply"][1]["status"] == "filled", hidden_req_box

    # Protocol mismatch is disabled with a clear reason; unknown client and
    # extension versions are diagnostic only and keep actions when protocol and
    # declared capabilities match.
    proto_ext = hub.spawn_agent_ext("pi", session_id="proto-session",
                                    surface_id="surf-proto-agent",
                                    workspace_id="ws-proto-agent")
    bad_proto = proto_ext.register(protocol_version="1")
    assert bad_proto["status"] == 200 and bad_proto["data"]["ok"] is True, bad_proto
    assert bad_proto["data"]["actions"] == [] \
        and bad_proto["data"]["capability_reason"] == "protocol_version_unverified", bad_proto
    new_client = proto_ext.register(protocol_version="2", client_version="99.9.9",
                                    instance_id="inst-proto-2", session_id="proto-session-2")
    assert new_client["status"] == 200 and new_client["data"]["ok"] is True, new_client
    assert sorted(new_client["data"]["actions"]) == ["fill", "submit"], new_client
    assert new_client["data"].get("capability_reason") in (None, ""), new_client
    stale_ext = proto_ext.register(protocol_version="2", client_version="99.9.9",
                                   extension_version="0.9.0",
                                   instance_id="inst-proto-3", session_id="proto-session-3")
    assert stale_ext["status"] == 200 and stale_ext["data"]["ok"] is True, stale_ext
    assert sorted(stale_ext["data"]["actions"]) == ["fill", "submit"], stale_ext
    assert stale_ext["data"].get("capability_reason") in (None, ""), stale_ext

    # Re-register pi with the intended instance so later steps use stable creds.
    rpi = pi.register(instance_id="inst-pi-2", session_id="shared-native")
    assert rpi["status"] == 200 and rpi["data"]["ok"] is True, rpi
    pi_creds = rpi["data"]
    romp = omp.register(instance_id="inst-omp-1", session_id="shared-native")
    assert romp["status"] == 200 and romp["data"]["ok"] is True, romp
    omp_creds = romp["data"]
    assert pi_creds["generation"] != omp_creds["generation"]
    assert sorted(pi_creds["actions"]) == ["fill", "submit"]
    assert sorted(omp_creds["actions"]) == ["fill", "submit"]

    # Same native session id on two agents: target without agent/generation or
    # with the other agent's generation/surface never delivers to either.
    base = {"session_id": "shared-native", "surface_id": "surf-omp",
            "workspace_id": "shared-ws", "agent": "omp", "generation": omp_creds["generation"]}
    variants = [
        ({**base, "agent": "pi"}, "target_mismatch"),
        ({**base, "generation": omp_creds["generation"] + 100}, "target_mismatch"),
        ({k: v for k, v in base.items() if k != "generation"}, "target_mismatch"),
        ({**base, "surface_id": "surf-pi"}, "target_mismatch"),
    ]
    for i, (target, code) in enumerate(variants):
        st, reply = signed_request(hub.port, "/request", {
            "request_id": f"wrong-route-{i}", "target_version": 1, "action": "fill",
            "text": f"must-not-arrive-{i}", "target": target, "timeout_ms": 120,
        }, "control", hub.state["control_token"], timeout=4.0)
        assert st == 200 and reply["ok"] is False and reply["code"] == code and reply["definite"] is True, (target, st, reply)
    for ext in (pi, omp):
        r = ext.poll(wait_ms=0)
        assert r["status"] == 200 and (r["data"] or {}).get("next") is None, r

    # Incorrect session credential/key cannot poll or complete the other agent's request.
    st, cross_poll = signed_request(
        hub.port, "/poll", {}, "session", pi_creds["session_secret"],
        key_id=omp_creds["key_id"], timeout=2.0)
    assert st == 401, (st, cross_poll)

    # Valid fill to omp only; accepted result is a separate status, not success.
    box = {}

    def send_valid():
        box["reply"] = signed_request(hub.port, "/request", {
            "request_id": "omp-fill-1", "target_version": 11, "action": "fill",
            "text": "中文 shared-session payload", "target": base, "timeout_ms": 2500,
        }, "control", hub.state["control_token"], timeout=6.0)
    t = threading.Thread(target=send_valid)
    t.start()
    item = _poll_until_item(omp)
    assert item["request_id"] == "omp-fill-1" and item["text"] == "中文 shared-session payload", item
    assert item.get("session_id") == "shared-native" and int(item.get("generation")) == int(omp_creds["generation"]), item
    assert pi.poll(wait_ms=0)["data"].get("next") is None
    # Cross-agent result token cannot complete omp (key identifies pi's session).
    st, cross_res = signed_request(
        hub.port, "/result", {"request_id": "omp-fill-1", "target_version": 11,
                              "action": "fill", "ok": True, "status": "filled", "definite": True},
        "session", pi_creds["session_secret"], key_id=pi_creds["key_id"], timeout=2.0)
    assert st == 200 and cross_res.get("ok") is False, (st, cross_res)
    res_reply = omp.result(item, ok=True, status="accepted", definite=True)
    assert res_reply["status"] == 200 and res_reply["data"]["ok"] is True, res_reply
    t.join(timeout=4.0)
    ctrl_status, ctrl_reply = box["reply"]
    assert ctrl_status == 200 and ctrl_reply["ok"] is False, ctrl_reply
    assert ctrl_reply["status"] == "accepted" and ctrl_reply["definite"] is False and ctrl_reply["code"] == "accepted", ctrl_reply
    # Duplicate replay of a completed request returns the same result and no new delivery.
    st, replay = signed_request(hub.port, "/request", {
        "request_id": "omp-fill-1", "target_version": 11, "action": "fill",
        "text": "中文 shared-session payload", "target": base, "timeout_ms": 800,
    }, "control", hub.state["control_token"], timeout=4.0)
    assert st == 200 and replay["status"] == "accepted" and replay["request_id"] == "omp-fill-1", replay
    assert omp.poll(wait_ms=0)["data"].get("next") is None
    # Same request_id with a different body is rejected, not replayed.
    st, conflict = signed_request(hub.port, "/request", {
        "request_id": "omp-fill-1", "target_version": 11, "action": "fill",
        "text": "different body", "target": base, "timeout_ms": 500,
    }, "control", hub.state["control_token"], timeout=4.0)
    assert st == 400 and conflict["code"] == "request_id_conflict", (st, conflict)

    # Declared action intersection: submit disabled for pi session that only declares fill.
    pi_fill_only = hub.spawn_agent_ext("pi", session_id="fill-only", surface_id="surf-fill-only",
                                       workspace_id="ws-fill-only")
    rfo = pi_fill_only.register(capabilities={"fill": True, "submit": False})
    assert rfo["status"] == 200 and rfo["data"]["actions"] == ["fill"], rfo
    fo_target = {"session_id": "fill-only", "surface_id": "surf-fill-only",
                 "workspace_id": "ws-fill-only", "agent": "pi",
                 "generation": rfo["data"]["generation"]}
    st, denied = signed_request(hub.port, "/request", {
        "request_id": "pi-submit-denied", "target_version": 1, "action": "submit",
        "text": "must be rejected", "target": fo_target, "timeout_ms": 150,
    }, "control", hub.state["control_token"], timeout=4.0)
    assert st == 200 and denied["ok"] is False and denied["code"] == "unsupported_action" and denied["definite"] is True, denied
    assert pi_fill_only.poll(wait_ms=0)["data"].get("next") is None

    # Timeout before delivery: resending identical request_id returns original timeout, no queue.
    timeout_payload = {
        "request_id": "timeout-replay", "target_version": 1, "action": "fill",
        "text": "never delivered", "target": fo_target, "timeout_ms": 120,
    }
    _, out1 = signed_request(hub.port, "/request", timeout_payload, "control",
                             hub.state["control_token"], timeout=4.0)
    assert out1["code"] == "target_timeout", out1
    _, out2 = signed_request(hub.port, "/request", timeout_payload, "control",
                             hub.state["control_token"], timeout=4.0)
    assert out2["code"] == "target_timeout" and out2["request_id"] == "timeout-replay", out2
    assert pi_fill_only.poll(wait_ms=0)["data"].get("next") is None

    # Long poll started before extension reload/switch returns 401 and gets no text.
    old_omp_creds = {"key_id": omp_creds["key_id"], "session_secret": omp_creds["session_secret"]}
    poll_box = {}

    def old_long_poll():
        poll_box["reply"] = omp.poll(wait_ms=2000, creds=old_omp_creds, timeout=5.0)
    tp = threading.Thread(target=old_long_poll)
    tp.start()
    time.sleep(0.25)
    rotated = omp.register(instance_id="inst-omp-reloaded", session_id="thread-omp-new")
    assert rotated["status"] == 200 and rotated["data"]["ok"] is True, rotated
    tp.join(timeout=4.0)
    assert poll_box["reply"]["status"] == 401, poll_box
    assert rotated["data"]["generation"] != omp_creds["generation"]
    # A pending target request bound to the old generation is cancelled definitely on replacement.
    old_req_box = {}
    def old_request():
        old_req_box["reply"] = signed_request(hub.port, "/request", {
            "request_id": "old-gen-pending", "target_version": 1, "action": "fill",
            "text": "stale generation", "target": fo_target, "timeout_ms": 1500,
        }, "control", hub.state["control_token"], timeout=5.0)
    tr = threading.Thread(target=old_request)
    tr.start()
    time.sleep(0.2)
    replaced_fill_only = pi_fill_only.register(instance_id="inst-fill-only-2",
                                              session_id="fill-only-new")
    assert replaced_fill_only["status"] == 200 and replaced_fill_only["data"]["ok"] is True, replaced_fill_only
    tr.join(timeout=4.0)
    assert old_req_box["reply"][1]["ok"] is False and old_req_box["reply"][1]["definite"] is True, old_req_box
    assert old_req_box["reply"][1]["code"] == "session_replaced", old_req_box
    old_fo_creds = {"key_id": rfo["data"]["key_id"],
                    "session_secret": rfo["data"]["session_secret"]}
    assert pi_fill_only.poll(wait_ms=0, creds=old_fo_creds)["status"] == 401
    # Old generation target is rejected; new thread target accepts one delivery.
    st, stale = signed_request(hub.port, "/request", {
        "request_id": "stale-gen-2", "target_version": 2, "action": "fill",
        "text": "stale", "target": base, "timeout_ms": 120,
    }, "control", hub.state["control_token"], timeout=4.0)
    assert st == 200 and stale["ok"] is False and stale["code"] == "target_mismatch", stale
    new_target = {"session_id": "thread-omp-new", "surface_id": "surf-omp",
                  "workspace_id": "shared-ws", "agent": "omp",
                  "generation": rotated["data"]["generation"]}
    new_box = {}
    def new_req():
        new_box["reply"] = signed_request(hub.port, "/request", {
            "request_id": "new-gen-1", "target_version": 3, "action": "fill",
            "text": "new thread only", "target": new_target, "timeout_ms": 2000,
        }, "control", hub.state["control_token"], timeout=5.0)
    tn = threading.Thread(target=new_req)
    tn.start()
    item_new = _poll_until_item(omp)
    assert item_new["request_id"] == "new-gen-1" and item_new["text"] == "new thread only", item_new
    omp.result(item_new, ok=True, status="filled", definite=True)
    tn.join(timeout=4.0)
    assert new_box["reply"][1]["ok"] is True and new_box["reply"][1]["status"] == "filled", new_box

    # Revoking one agent cancels its undelivered pending immediately and leaves the other intact.
    pi_pending_box = {}
    pi_target = {"session_id": "shared-native", "surface_id": "surf-pi",
                 "workspace_id": "shared-ws", "agent": "pi",
                 "generation": pi_creds["generation"]}
    def pi_pending():
        pi_pending_box["reply"] = signed_request(hub.port, "/request", {
            "request_id": "pi-revoke-pending", "target_version": 1, "action": "fill",
            "text": "cancel before deliver", "target": pi_target, "timeout_ms": 2500,
        }, "control", hub.state["control_token"], timeout=5.0)
    tpi = threading.Thread(target=pi_pending)
    tpi.start()
    time.sleep(0.2)
    st, rev = signed_request(hub.port, "/control/revoke_agent", {"agent": "pi"}, "control",
                             hub.state["control_token"], timeout=3.0)
    assert st == 200 and rev["ok"] is True and rev["agent"] == "pi", rev
    tpi.join(timeout=4.0)
    assert pi_pending_box["reply"][1]["ok"] is False and pi_pending_box["reply"][1]["code"] == "agent_revoked", pi_pending_box
    assert pi.poll(wait_ms=0)["status"] == 401
    # Disabled pi cannot re-register; omp still registers/receives after revoke.
    re_pi = pi.register(instance_id="inst-pi-after-revoke", session_id="shared-native")
    assert re_pi["status"] == 403 and re_pi["data"]["error"] == "agent_disabled", re_pi
    omp2 = hub.spawn_agent_ext("omp", session_id="omp-after-revoke", surface_id="surf-omp2",
                               workspace_id="shared-ws")
    r2 = omp2.register()
    assert r2["status"] == 200 and r2["data"]["ok"] is True, r2
    t2 = {"session_id": "omp-after-revoke", "surface_id": "surf-omp2",
          "workspace_id": "shared-ws", "agent": "omp", "generation": r2["data"]["generation"]}
    box2 = {}
    def req2():
        box2["reply"] = signed_request(hub.port, "/request", {
            "request_id": "omp-after-revoke", "target_version": 1, "action": "fill",
            "text": "omp still works", "target": t2, "timeout_ms": 1500,
        }, "control", hub.state["control_token"], timeout=5.0)
    th2 = threading.Thread(target=req2)
    th2.start()
    item2 = _poll_until_item(omp2)
    omp2.result(item2, ok=True, status="filled", definite=True)
    th2.join(timeout=4.0)
    assert box2["reply"][1]["ok"] is True and box2["reply"][1]["status"] == "filled", box2

    # A live session of the rotated agent is invalidated by enable_agent; an
    # undelivered pending request settles definitely as agent_revoked.
    old_omp2_pending = {}
    def _old_omp2_pending():
        old_omp2_pending["reply"] = signed_request(hub.port, "/request", {
            "request_id": "omp-rotate-pending", "target_version": 2, "action": "fill",
            "text": "cancel before rotation", "target": t2, "timeout_ms": 2500,
        }, "control", hub.state["control_token"], timeout=6.0)
    t_rot_pending = threading.Thread(target=_old_omp2_pending)
    t_rot_pending.start()
    time.sleep(0.2)

    # setup-agent CLI rotates/removes only this agent's secret; enable_agent reloads it without restart.
    proc = subprocess.run([go_binary, "setup-agent", "--state-file", str(hub.state_file),
                           "--agent", "omp", "--json"], capture_output=True, text=True, timeout=10)
    assert proc.returncode == 0, proc.stderr
    setup = json.loads(proc.stdout.strip().splitlines()[-1])
    assert setup["ok"] is True and setup["agent"] == "omp" and setup["secret"], setup
    rotated_secret = setup["secret"]
    assert rotated_secret != omp_secret
    assert hub.state["control_token"] not in proc.stdout and hub.state["bootstrap_token"] not in proc.stdout
    # --ensure reuses the existing secret on install/update without rewriting it.
    state_before_ensure = read_json(hub.state_file)
    proc_ensure = subprocess.run([go_binary, "setup-agent", "--state-file", str(hub.state_file),
                                  "--agent", "omp", "--ensure", "--json"],
                                 capture_output=True, text=True, timeout=10)
    assert proc_ensure.returncode == 0, proc_ensure.stderr
    ensured = json.loads(proc_ensure.stdout.strip().splitlines()[-1])
    assert ensured["ok"] is True and ensured["secret"] == rotated_secret, ensured
    assert read_json(hub.state_file) == state_before_ensure, "ensure rewrote state"
    state_now = read_json(hub.state_file)
    assert state_now["control_token"] == hub.state["control_token"]
    assert state_now["bootstrap_token"] == hub.state["bootstrap_token"]
    assert state_now["agent_secrets"]["pi"] == pi_secret and state_now["agent_secrets"]["omp"] == rotated_secret
    # Before enable_agent the hub still holds the old in-memory secret; after enable it accepts the new one.
    omp3 = hub.spawn_agent_ext("omp", session_id="rotated-session", surface_id="surf-omp3",
                               workspace_id="shared-ws", secret=rotated_secret)
    before = omp3.register()
    assert before["status"] == 401 and before["data"]["error"] == "agent_auth_failed", before
    st, en = signed_request(hub.port, "/control/enable_agent", {"agent": "omp"}, "control",
                            hub.state["control_token"], timeout=3.0)
    assert st == 200 and en["ok"] is True and en["configured"] is True, en
    t_rot_pending.join(timeout=4.0)
    rot_reply = old_omp2_pending.get("reply")
    assert rot_reply and rot_reply[0] == 200 and rot_reply[1]["ok"] is False \
        and rot_reply[1]["definite"] is True \
        and rot_reply[1]["code"] in ("agent_revoked", "session_closed"), rot_reply
    old_omp2_poll = omp2.poll(wait_ms=0)
    assert old_omp2_poll["status"] == 401, old_omp2_poll
    st_after_rot, status_after_rot = hub.status()
    assert st_after_rot == 200 and not any(
        s.get("surface_id") == "surf-omp2" for s in status_after_rot.get("sessions", [])
    ), status_after_rot
    after = omp3.register()
    assert after["status"] == 200 and after["data"]["ok"] is True, after
    # Old secret no longer accepted by the reloaded hub.
    old_after = pi.signed("/agents/register", {"session_id": "x", "instance_id": "i",
                                               "client_version": "19.7.0",
                                               "extension_version": "1.2.0",
                                               "protocol_version": "2"},
                          role="agent", secret=omp_secret, agent="omp")
    assert old_after["status"] == 401 and old_after["data"]["error"] == "agent_auth_failed", old_after
    # Removing the secret makes the agent not configured after reload; Claude secrets stay intact.
    rm = subprocess.run([go_binary, "setup-agent", "--state-file", str(hub.state_file),
                         "--agent", "omp", "--remove", "--json"], capture_output=True, text=True, timeout=10)
    assert rm.returncode == 0, rm.stderr
    rm_data = json.loads(rm.stdout.strip().splitlines()[-1])
    assert rm_data["removed"] is True and "secret" not in rm_data, rm_data
    state_after_rm = read_json(hub.state_file)
    assert "omp" not in (state_after_rm.get("agent_secrets") or {})
    assert state_after_rm["control_token"] == hub.state["control_token"]
    st, en2 = signed_request(hub.port, "/control/enable_agent", {"agent": "omp"}, "control",
                             hub.state["control_token"], timeout=3.0)
    assert st == 200 and en2["ok"] is True and en2["configured"] is False, en2
    not_configured = omp3.register()
    assert not_configured["status"] == 403 and not_configured["data"]["error"] == "agent_not_configured", not_configured

    # Concurrent setup-agent updates must serialize read-modify-write; neither
    # agent's freshly generated secret may be lost by the other process.
    procs = []
    for agent in ("pi", "omp"):
        procs.append(subprocess.Popen(
            [go_binary, "setup-agent", "--state-file", str(hub.state_file),
             "--agent", agent, "--json"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        ))
    secrets_issued = {}
    for agent, p in zip(("pi", "omp"), procs):
        out, err = p.communicate(timeout=15)
        assert p.returncode == 0, (agent, err, out)
        parsed = json.loads(out.strip().splitlines()[-1])
        assert parsed.get("ok") is True and parsed.get("secret"), parsed
        secrets_issued[agent] = parsed["secret"]
    state_concurrent = read_json(hub.state_file)
    assert state_concurrent["agent_secrets"]["pi"] == secrets_issued["pi"], state_concurrent
    assert state_concurrent["agent_secrets"]["omp"] == secrets_issued["omp"], state_concurrent
    assert state_concurrent["control_token"] == hub.state["control_token"]
    assert state_concurrent["bootstrap_token"] == hub.state["bootstrap_token"]


def test_claude_handshake_versions(hub: HubProc) -> None:
    # Protocol mismatches register as diagnostic sessions with no actions;
    # template version is diagnostic metadata only and keeps declared actions.
    stale = hub.spawn_agent(session_id="stale-plugin-session", surface_id="surf-stale",
                            workspace_id="ws-stale",
                            extra_args=["--no-poll", "--template-version", "0.2.0"])
    stale.wait_registered()
    wait_until(lambda: any(s.get("session_id") == "stale-plugin-session"
                           for s in hub.status()[1].get("sessions", [])),
               4.0, msg="stale plugin session registered")
    stale_row = next(s for s in hub.status()[1]["sessions"]
                     if s.get("session_id") == "stale-plugin-session")
    assert sorted(stale_row.get("actions") or []) == ["fill", "submit"], stale_row
    assert stale_row.get("capability_reason") in (None, ""), stale_row
    bad_proto = hub.spawn_agent(session_id="bad-proto-session", surface_id="surf-proto",
                                workspace_id="ws-proto",
                                extra_args=["--no-poll", "--protocol-version", "1"])
    bad_proto.wait_registered()
    wait_until(lambda: any(s.get("session_id") == "bad-proto-session"
                           for s in hub.status()[1].get("sessions", [])),
               4.0, msg="bad protocol session registered")
    proto_row = next(s for s in hub.status()[1]["sessions"]
                     if s.get("session_id") == "bad-proto-session")
    assert proto_row.get("actions") == [] and proto_row.get("capability_reason") == "protocol_version_unverified", proto_row
    good = hub.spawn_agent(session_id="good-handshake-session", surface_id="surf-good",
                           workspace_id="ws-good", extra_args=["--no-poll"])
    good.wait_registered()
    wait_until(lambda: any(s.get("session_id") == "good-handshake-session"
                           for s in hub.status()[1].get("sessions", [])),
               4.0, msg="good handshake session registered")
    good_row = next(s for s in hub.status()[1]["sessions"]
                    if s.get("session_id") == "good-handshake-session")
    assert sorted(good_row.get("actions") or []) == ["fill", "submit"], good_row
    assert good_row.get("capability_reason") in (None, ""), good_row


def test_python_hub_remains_claude_only(hub: HubProc) -> None:
    st, health, _ = send_health(hub.port)
    assert st == 200 and health["ok"] is True
    assert "multi_agent_v1" not in health.get("capabilities", []), "python hub must not advertise multi-agent"
    st, raw, _ = http_request(hub.port, "POST", "/agents/register", body=b"{}",
                              headers={"Content-Type": "application/json"})
    assert st == 403 and isinstance(raw, dict) and raw.get("error") == "agent_backend_unsupported", (st, raw)
    assert "Go Hub" in str(raw.get("message", "")), raw
    st, data = signed_request(hub.port, "/control/revoke_agent", {"agent": "pi"}, "control",
                              hub.state["control_token"], timeout=2.0)
    assert st in (404, 401), (st, data)


def test_tmux_targets(hub: HubProc) -> None:
    tmux_bin = find_tmux_binary()
    if not tmux_bin:
        print("SKIP tmux contract tests (tmux not installed)")
        return
    st, health, _ = send_health(hub.port)
    assert st == 200 and "tmux_v1" in (health.get("capabilities") or []), health
    servers: list[TmuxServer] = []
    try:
        # ---------- basic register / delivery / identity mismatch ----------
        server = TmuxServer(tmux_bin)
        servers.append(server)
        server.start()
        agent = TmuxAgent(hub, "tmux-basic-session")
        pane = server.start_command("basic", agent.argv)
        info = agent.info()
        pane_info = server.pane_info(pane)
        wait_until(lambda: any(s.get("session_id") == "tmux-basic-session"
                               for s in (hub.status()[1] or {}).get("sessions", [])),
                   4.0, msg="tmux session registered")
        rows = [s for s in hub.status()[1]["sessions"] if s.get("session_id") == "tmux-basic-session"]
        assert len(rows) == 1, rows
        session = rows[0]
        loc = session.get("location") or {}
        assert loc.get("type") == "tmux", session
        assert loc.get("pane_id") == pane, (loc, pane)
        assert loc.get("socket") == server.socket, loc
        assert int(loc.get("server_pid")) == server.server_pid(), loc
        assert loc.get("server_start") == server.server_start(), loc
        assert loc.get("pane_tty") == pane_info["pane_tty"], (loc, pane_info)
        assert session.get("generation") is not None, session
        target = tmux_target_for(session)

        # Wrong pane / socket / server generation / generation / agent never deliver.
        for label, bad in (
            ("wrong pane", tmux_target_for(session, location={**loc, "pane_id": "%9999"})),
            ("wrong socket", tmux_target_for(session, location={**loc, "socket": "/tmp/not-a-socket"})),
            ("wrong server start", tmux_target_for(session, location={**loc, "server_start": "stale start"})),
            ("wrong generation", tmux_target_for(session, generation=int(session["generation"]) + 100)),
            ("wrong agent", tmux_target_for(session, agent="pi")),
            ("missing location", {"session_id": session["session_id"], "agent": "claude"}),
        ):
            (st, reply), _rid = tmux_request(hub, bad, text="must-not-deliver-" + label, timeout_ms=400)
            assert st == 200 and reply.get("ok") is False and reply.get("definite") is True, (label, st, reply)
            assert reply.get("code") in ("target_mismatch", "target_unavailable", "invalid_target"), (label, reply)
        assert len(agent.delivered()) == 0, agent.delivered()

        # Valid fill delivers exactly once and returns the correlated receipt.
        thread, box, rid = tmux_control_async(hub, target, text="tmux fill hello", action="fill")
        thread.join(timeout=6.0)
        assert box.get("reply"), box
        st, reply = box["reply"]
        assert st == 200 and reply.get("ok") is True and reply.get("status") == "filled", (st, reply)
        assert reply.get("request_id") == rid, reply
        delivered = agent.delivered()
        assert len(delivered) == 1 and delivered[0]["text"] == "tmux fill hello", delivered
        assert delivered[0]["request_id"] == rid, delivered

        # Rejected shell takeover / replacement scene: a shell prompt regains
        # foreground and no characters are written to it.
        shell_agent = TmuxAgent(hub, "tmux-shell-session")
        shell_pane = server.start_shell("repl")
        server.send_line(shell_pane, shell_agent.command_line())
        shell_info = shell_agent.info(timeout=8.0)
        wait_until(lambda: any(s.get("session_id") == "tmux-shell-session" and s.get("live")
                               for s in (hub.status()[1] or {}).get("sessions", [])),
                   4.0, msg="shell tmux session registered")
        shell_row = next(s for s in hub.status()[1]["sessions"]
                         if s.get("session_id") == "tmux-shell-session")
        shell_target = tmux_target_for(shell_row)
        # Confirm pane identity works before takeover (delivery check without sending).
        ok_reval, reason, loc2, _ = None, None, None, None
        # Kill the fake client -> shell prompt takes over the pane.
        os.kill(int(shell_info["pid"]), signal.SIGTERM)
        wait_until(lambda: not pid_exists(int(shell_info["pid"])), 4.0, msg="shell agent exited")
        time.sleep(0.3)
        before_screen = server.run(["capture-pane", "-p", "-t", shell_pane], check=False).stdout
        (st, reply), _rid = tmux_request(hub, shell_target, text="shell-should-not-receive", timeout_ms=600)
        assert st == 200 and reply.get("ok") is False and reply.get("definite") is True, (st, reply)
        assert reply.get("code") in ("target_unavailable", "target_mismatch", "invalid_target"), reply
        after_screen = server.run(["capture-pane", "-p", "-t", shell_pane], check=False).stdout
        assert "shell-should-not-receive" not in after_screen, after_screen
        assert after_screen.count("shell-should-not-receive") == before_screen.count("shell-should-not-receive")
        assert len(shell_agent.delivered()) == 0, shell_agent.delivered()

        # Client replacement in the same pane: old target rejected, new target fills.
        replacement = TmuxAgent(hub, "tmux-replacement-session")
        server.send_line(shell_pane, replacement.command_line())
        replacement.info(timeout=8.0)
        wait_until(lambda: any(s.get("session_id") == "tmux-replacement-session" and s.get("live")
                               for s in (hub.status()[1] or {}).get("sessions", [])),
                   4.0, msg="replacement session registered")
        new_row = next(s for s in hub.status()[1]["sessions"]
                       if s.get("session_id") == "tmux-replacement-session")
        assert new_row["location"]["pane_id"] == shell_row["location"]["pane_id"], (new_row, shell_row)
        assert int(new_row["generation"]) != int(shell_row["generation"]), (new_row, shell_row)
        (st, old_reply), _rid = tmux_request(hub, shell_target, text="old-target-text", timeout_ms=600)
        assert st == 200 and old_reply.get("ok") is False and old_reply.get("definite") is True, old_reply
        assert old_reply.get("code") in ("target_unavailable", "target_mismatch"), old_reply
        new_target = tmux_target_for(new_row)
        thread, box, rid = tmux_control_async(hub, new_target, text="replacement submit", action="submit")
        thread.join(timeout=6.0)
        st, reply = box.get("reply", (0, None))
        assert st == 200 and reply.get("ok") is True and reply.get("status") == "submitted", (st, reply)
        assert len(replacement.delivered()) == 1 and replacement.delivered()[0]["text"] == "replacement submit"
        assert len(shell_agent.delivered()) == 0
        screen = server.run(["capture-pane", "-p", "-t", shell_pane], check=False).stdout
        assert "old-target-text" not in screen
        assert "replacement submit" not in screen

        # Spoofed registration: reported pane does not match the observed TTY pane.
        spoof = TmuxAgent(hub, "tmux-spoof-session",
                          location_json=json.dumps({"type": "tmux", "pane_id": pane,
                                                    "socket": server.socket,
                                                    "server_pid": server.server_pid()}))
        server.start_command("spoof", spoof.argv)
        result = spoof.wait_result(timeout=6.0)
        assert "failed" in result, result
        assert result["failed"].get("error") in ("location_mismatch", "pane_mismatch"), result
        assert not any(s.get("session_id") == "tmux-spoof-session"
                       for s in hub.status()[1].get("sessions", []))

        # ---------- server rebuild invalidates old generation ----------
        old_pid = server.server_pid()
        old_target = target
        server.run(["kill-server"], check=False)
        wait_until(lambda: not pid_exists(old_pid), 4.0, msg="old tmux server exited")
        try:
            os.unlink(server.socket)
        except FileNotFoundError:
            pass
        server.started = False
        server.start()
        assert server.server_pid() != old_pid, "tmux server restarted with a new pid"
        rebuilt = TmuxAgent(hub, "tmux-rebuilt-session")
        rebuilt_pane = server.start_command("rebuilt", rebuilt.argv)
        rebuilt.info()
        wait_until(lambda: any(s.get("session_id") == "tmux-rebuilt-session" and s.get("live")
                               for s in (hub.status()[1] or {}).get("sessions", [])),
                   4.0, msg="rebuilt session registered")
        rebuilt_row = next(s for s in hub.status()[1]["sessions"]
                           if s.get("session_id") == "tmux-rebuilt-session")
        assert rebuilt_row["location"]["pane_id"] == rebuilt_pane
        assert int(rebuilt_row["location"]["server_pid"]) == server.server_pid()
        (st, old_reply), _rid = tmux_request(hub, old_target, text="pre-rebuild-old", timeout_ms=600)
        assert st == 200 and old_reply.get("ok") is False and old_reply.get("definite") is True, old_reply
        assert old_reply.get("code") in ("target_unavailable", "target_mismatch"), old_reply
        # Old server instance location against new session id is also rejected.
        stale_loc_target = tmux_target_for(rebuilt_row, location={**rebuilt_row["location"],
                                                                  "server_pid": old_pid})
        (st, stale_reply), _rid = tmux_request(hub, stale_loc_target, text="stale-server-pid", timeout_ms=600)
        assert st == 200 and stale_reply.get("ok") is False and stale_reply.get("definite") is True, stale_reply
        assert stale_reply.get("code") in ("target_unavailable", "target_mismatch"), stale_reply
        thread, box, rid = tmux_control_async(hub, tmux_target_for(rebuilt_row), text="rebuilt fill", action="fill")
        thread.join(timeout=6.0)
        st, reply = box.get("reply", (0, None))
        assert st == 200 and reply.get("ok") is True and reply.get("status") == "filled", (st, reply)
        assert len(rebuilt.delivered()) == 1 and rebuilt.delivered()[0]["text"] == "rebuilt fill"
    finally:
        for srv in servers:
            try:
                srv.cleanup()
            except Exception:
                pass


def pid_exists(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True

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

        hub_handshake = make()
        test_claude_handshake_versions(hub_handshake)
        passed.append("claude_handshake_versions")
        hub_handshake.stop()

        hub_tmux = make()
        try:
            test_tmux_targets(hub_tmux)
            passed.append("tmux_targets")
        finally:
            hub_tmux.cleanup()

        if backend == "go" and binary:
            test_go_binary_metadata(binary)
            passed.append("go_binary_metadata")
            hub_agents = make()
            test_multi_agent_capabilities_and_isolation(hub_agents, binary)
            passed.append("multi_agent_protocol_and_isolation")
            hub_tmux_agents = make()
            try:
                test_tmux_multi_agent(hub_tmux_agents)
                passed.append("tmux_multi_agent")
            finally:
                hub_tmux_agents.cleanup()
            hub_agents.cleanup()
        else:
            hub_py = make()
            test_python_hub_remains_claude_only(hub_py)
            passed.append("claude_only_capabilities")
            hub_py.stop()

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
