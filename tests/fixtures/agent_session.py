#!/usr/bin/env python3
"""Manual fake Pi/OMP extension process for receiver hub protocol tests.

The file is copied by tests to a temporary executable named exactly ``pi`` or
``omp`` so the hub's process-identity check sees that command line name while
lsof attributes the loopback connection to this real OS process. It never
touches a real agent or terminal; commands arrive over stdin as JSON lines and
each reply is printed as one JSON line (with cmd_id when provided).

Commands:
  register  {session_id?, instance_id?, client_version?, extension_version?,
             protocol_version?, capabilities?, secret?, agent?}
  poll      {wait_ms?, creds?}
  result    {item? or request fields..., status?, ok?, definite?, code?, message?}
  signed    {role, secret, path, body, agent?, key_id?, nonce?, ts?}
  info      {}
"""
from __future__ import annotations

import argparse
import hashlib
import hmac
import http.client
import json
import os
import secrets
import signal
import sys
import threading
import time
import urllib.parse

PROTOCOL_VERSION = "2"


def now_ms() -> int:
    return int(time.time() * 1000)


def compact_json(body) -> bytes:
    return json.dumps(body, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def sign_headers(method: str, path: str, raw: bytes, role: str, secret: str,
                 key_id: str = "", agent: str = "", nonce: str | None = None,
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
        "Connection": "close",
        "X-S2T-Protocol": PROTOCOL_VERSION,
        "X-S2T-Role": role,
        "X-S2T-Nonce": nonce,
        "X-S2T-Ts": ts,
        "X-S2T-Mac": mac,
    }
    if key_id:
        headers["X-S2T-Key"] = key_id
    if agent:
        headers["X-S2T-Agent"] = agent
    return headers


def http_post(host: str, port: int, path: str, raw: bytes,
              headers: dict[str, str], timeout: float = 5.0):
    conn = http.client.HTTPConnection(host, port, timeout=timeout)
    try:
        conn.request("POST", path, body=raw, headers=headers)
        resp = conn.getresponse()
        payload = resp.read()
        status = resp.status
    finally:
        try:
            conn.close()
        except Exception:
            pass
    data = None
    if payload:
        try:
            data = json.loads(payload.decode("utf-8"))
        except Exception:
            data = None
    return status, data


class Worker:
    def __init__(self, args: argparse.Namespace, output_lock: threading.Lock):
        self.args = args
        self.output_lock = output_lock
        parsed = urllib.parse.urlparse(args.url)
        self.host = parsed.hostname or "127.0.0.1"
        self.port = parsed.port or 80
        self.secret = os.environ.get("S2T_AGENT_SECRET", "")
        self.state_lock = threading.Lock()
        self.creds: dict = {}

    def output(self, obj: dict) -> None:
        with self.output_lock:
            sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
            sys.stdout.flush()

    def request_signed(self, path: str, body: dict, role: str, secret: str, *,
                       agent: str = "", key_id: str = "", nonce: str | None = None,
                       ts: str | None = None, timeout: float = 5.0):
        raw = compact_json(body)
        headers = sign_headers("POST", path, raw, role, secret, key_id, agent, nonce, ts)
        status, data = http_post(self.host, self.port, path, raw, headers, timeout=timeout)
        return status, data

    def handle(self, cmd: dict) -> dict:
        name = cmd.get("cmd")
        if name == "register":
            with self.state_lock:
                session_id = str(cmd.get("session_id", getattr(self.args, "session_id", "") or ""))
                instance_id = str(cmd.get("instance_id", self.args.instance_id or "inst-1"))
                client_version = str(cmd.get("client_version", self.args.client_version))
                extension_version = str(cmd.get("extension_version", self.args.extension_version))
                protocol_version = str(cmd.get("protocol_version", self.args.protocol_version))
                secret = str(cmd.get("secret", self.secret))
            agent_header = str(cmd.get("agent", self.args.agent))
            body = {
                "session_id": session_id,
                "instance_id": instance_id,
                "client_version": client_version,
                "extension_version": extension_version,
                "protocol_version": protocol_version,
                "capabilities": cmd.get("capabilities", {"fill": True, "submit": True}),
            }
            for identity_key in ("surface_id", "workspace_id"):
                if cmd.get(identity_key) is not None:
                    body[identity_key] = str(cmd[identity_key])
            if "instance_id" in cmd:
                self.args.instance_id = instance_id
            status, data = self.request_signed(
                "/agents/register", body, "agent", secret, agent=agent_header)
            if status == 200 and data and data.get("ok"):
                with self.state_lock:
                    self.creds = {
                        "key_id": data.get("key_id", ""),
                        "session_secret": data.get("session_secret", ""),
                        "generation": data.get("generation"),
                        "actions": data.get("actions"),
                        "session_id": session_id,
                        "instance_id": instance_id,
                    }
            return {"status": status, "data": data}
        if name == "poll":
            creds = cmd.get("creds")
            if creds is None:
                with self.state_lock:
                    creds = dict(self.creds)
            if not creds or not creds.get("session_secret"):
                return {"error": "not_registered"}
            wait_ms = int(cmd.get("wait_ms") or 0)
            body = {"wait_ms": wait_ms} if wait_ms > 0 else {}
            status, data = self.request_signed(
                "/poll", body, "session", creds["session_secret"],
                key_id=creds.get("key_id", ""), timeout=wait_ms / 1000.0 + 4.0)
            return {"status": status, "data": data}
        if name == "result":
            with self.state_lock:
                creds = dict(self.creds)
            if not creds or not creds.get("session_secret"):
                return {"error": "not_registered"}
            item = cmd.get("item") or {}
            body = {
                "request_id": cmd.get("request_id", item.get("request_id")),
                "target_version": cmd.get("target_version", item.get("target_version")),
                "action": cmd.get("action", item.get("action")),
                "ok": bool(cmd.get("ok", True)),
                "status": cmd.get("status"),
                "definite": bool(cmd.get("definite", True)),
            }
            if body["status"] is None:
                del body["status"]
            for key in ("code", "message"):
                if cmd.get(key) is not None:
                    body[key] = cmd[key]
            status, data = self.request_signed(
                "/result", body, "session", creds["session_secret"],
                key_id=creds.get("key_id", ""))
            return {"status": status, "data": data}
        if name == "signed":
            status, data = self.request_signed(
                cmd["path"], cmd.get("body") or {}, cmd["role"], cmd.get("secret", ""),
                agent=cmd.get("agent", ""), key_id=cmd.get("key_id", ""),
                nonce=cmd.get("nonce"), ts=cmd.get("ts"),
                timeout=float(cmd.get("timeout", 5.0)))
            return {"status": status, "data": data}
        if name == "info":
            with self.state_lock:
                creds = dict(self.creds)
            return {
                "pid": os.getpid(),
                "agent": self.args.agent,
                "surface_id": os.environ.get("CMUX_SURFACE_ID", ""),
                "workspace_id": os.environ.get("CMUX_WORKSPACE_ID", ""),
                "creds": creds,
            }
        if name == "exit":
            threading.Timer(0.05, lambda: os._exit(0)).start()
            return {"ok": True}
        return {"error": "unknown_command"}


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", required=True)
    parser.add_argument("--agent", choices=["pi", "omp"], required=True)
    parser.add_argument("--client-version", default="19.7.0")
    parser.add_argument("--extension-version", default="1.2.0")
    parser.add_argument("--protocol-version", default="2")
    parser.add_argument("--instance-id", default="inst-1")
    parser.add_argument("--session-id", default="")
    args = parser.parse_args(argv)
    out_lock = threading.Lock()
    worker = Worker(args, out_lock)
    worker.output({"ready": True, "pid": os.getpid(), "agent": args.agent})
    threads: list[threading.Thread] = []

    def run(cmd: dict):
        cmd_id = cmd.get("cmd_id")
        try:
            result = worker.handle(cmd)
        except Exception as exc:  # keep the process alive; tests read the error
            result = {"error": f"{type(exc).__name__}: {exc}"}
        if cmd_id is not None:
            result = {"cmd_id": cmd_id, **result}
        worker.output(result)

    for line in sys.stdin:
        if not line.strip():
            continue
        try:
            cmd = json.loads(line)
        except Exception as exc:
            worker.output({"error": f"invalid_json: {exc}"})
            continue
        if cmd.get("cmd") == "info" or cmd.get("cmd") == "exit":
            run(cmd)
            if cmd.get("cmd") == "exit":
                break
            continue
        thread = threading.Thread(target=run, args=(cmd,), daemon=True)
        thread.start()
        threads.append(thread)
    for thread in threads:
        thread.join(timeout=2.0)
    return 0


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
    raise SystemExit(main(sys.argv[1:]))
