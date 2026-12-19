#!/usr/bin/env python3
"""Fake Pi/OMP receiver extension process inside a real tmux pane.

Used by Go hub tmux target contract tests. The executable is copied under the
claimed agent name (pi/omp) so ps/lsof process identity matches, and the agent
secret comes from S2T_AGENT_SECRET (never argv). It reports the tmux location
from TMUX/TMUX_PANE and performs signed register/poll/result traffic.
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
from pathlib import Path


def now_ms() -> int:
    return int(time.time() * 1000)


def write_json_atomic(path: Path, obj: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp." + secrets.token_hex(4))
    tmp.write_text(json.dumps(obj, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, path)


class Events:
    def __init__(self, path: str | None):
        self.path = Path(path) if path else None
        self.lock = threading.Lock()

    def emit(self, **fields) -> None:
        if not self.path:
            return
        self.path.parent.mkdir(parents=True, exist_ok=True)
        rec = {"at_ms": now_ms(), "pid": os.getpid(), **fields}
        with self.lock:
            with self.path.open("a", encoding="utf-8") as f:
                f.write(json.dumps(rec, ensure_ascii=False) + "\n")
                f.flush()


class Client:
    def __init__(self, url: str, secret: str, agent: str):
        from urllib.parse import urlparse
        parsed = urlparse(url)
        self.host = parsed.hostname or "127.0.0.1"
        self.port = parsed.port or 80
        self.secret = secret
        self.agent = agent
        self.key_id = ""
        self.key_headers: dict[str, str] = {}

    def post(self, path: str, body: dict, role: str, key_id: str = "",
             timeout: float = 3.0):
        raw = json.dumps(body, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        nonce = secrets.token_hex(16)
        ts = str(now_ms())
        canonical = "\n".join([
            "s2t-receiver-v2", "POST", path, role, nonce, ts,
            hashlib.sha256(raw).hexdigest(),
        ])
        mac = hmac.new(self.secret.encode("utf-8"), canonical.encode("utf-8"),
                       hashlib.sha256).hexdigest()
        headers = {
            "Content-Type": "application/json",
            "Connection": "close",
            "X-S2T-Protocol": "2",
            "X-S2T-Role": role,
            "X-S2T-Nonce": nonce,
            "X-S2T-Ts": ts,
            "X-S2T-Mac": mac,
        }
        if role == "agent":
            headers["X-S2T-Agent"] = self.agent
        if key_id:
            headers["X-S2T-Key"] = key_id
        conn = http.client.HTTPConnection(self.host, self.port, timeout=timeout)
        try:
            conn.request("POST", path, body=raw, headers=headers)
            resp = conn.getresponse()
            payload = resp.read()
            status = resp.status
        except Exception:
            return 0, None
        finally:
            try:
                conn.close()
            except Exception:
                pass
        try:
            data = json.loads(payload.decode("utf-8")) if payload else None
        except Exception:
            data = None
        return status, data


def tmux_location():
    tmux = os.environ.get("TMUX", "")
    pane = os.environ.get("TMUX_PANE", "")
    parts = tmux.split(",")
    if len(parts) >= 2 and parts[0] and pane:
        try:
            return {"type": "tmux", "pane_id": pane, "socket": parts[0],
                    "server_pid": int(parts[1])}
        except ValueError:
            return None
    return None


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", required=True)
    parser.add_argument("--agent", required=True, choices=["pi", "omp"])
    parser.add_argument("--session-id", required=True)
    parser.add_argument("--instance-id", default=None)
    parser.add_argument("--client-version", default=None)
    parser.add_argument("--extension-version", default="1.2.0")
    parser.add_argument("--events", default=None)
    parser.add_argument("--info-file", default=None)
    parser.add_argument("--register-body-json", default=None)
    parser.add_argument("--result-delay-ms", type=int, default=0)
    args = parser.parse_args(argv)
    secret = os.environ.get("S2T_AGENT_SECRET", "")
    events = Events(args.events)
    instance_id = args.instance_id or "inst-" + secrets.token_hex(6)
    client_version = args.client_version or ("0.73.1" if args.agent == "pi" else "19.7.0")
    location = tmux_location()
    body = {
        "session_id": args.session_id,
        "instance_id": instance_id,
        "client_version": client_version,
        "extension_version": args.extension_version,
        "protocol_version": "2",
        "capabilities": {"fill": True, "submit": True},
        "surface_id": "",
        "workspace_id": "",
    }
    if args.register_body_json:
        try:
            body.update(json.loads(args.register_body_json))
        except Exception:
            pass
    if location and not args.register_body_json:
        body["location"] = location
    client = Client(args.url, secret, args.agent)

    def stopped(*_):
        raise SystemExit(0)
    signal.signal(signal.SIGTERM, stopped)
    signal.signal(signal.SIGINT, stopped)

    while True:
        status, data = client.post("/agents/register", body, "agent")
        if status == 200 and isinstance(data, dict) and data.get("ok") is True:
            client.key_id = str(data.get("key_id") or "")
            client.secret = str(data.get("session_secret") or "")
            generation = data.get("generation")
            events.emit(event="registered", generation=generation,
                        actions=data.get("actions"), capability_reason=data.get("capability_reason"))
            if args.info_file:
                write_json_atomic(Path(args.info_file), {
                    "pid": os.getpid(), "key_id": client.key_id, "session_secret": client.secret,
                    "generation": generation, "actions": data.get("actions"),
                    "location": data.get("location"), "instance_id": instance_id,
                })
            break
        if status == 403 and isinstance(data, dict):
            events.emit(event="register_failed", status=status, error=data.get("error"))
            return 2
        time.sleep(0.1)

    while True:
        status, data = client.post("/poll", {"wait_ms": 400}, "session", client.key_id)
        if status == 0 or data is None:
            time.sleep(0.1)
            continue
        if status == 401:
            code = (data or {}).get("error")
            if code in ("unknown_session", "session_closed", "session_expired"):
                # Re-register with the original install secret/headers.
                client.secret = secret
                client.key_id = ""
                status, data = client.post("/agents/register", body, "agent")
                if status == 200 and isinstance(data, dict) and data.get("ok"):
                    client.key_id = str(data.get("key_id") or "")
                    client.secret = str(data.get("session_secret") or "")
                    continue
            time.sleep(0.1)
            continue
        if status != 200 or not data.get("ok"):
            time.sleep(0.1)
            continue
        item = data.get("next")
        if not item:
            continue
        action = item.get("action")
        text = item.get("text") or ""
        events.emit(event="delivered", request_id=item.get("request_id"),
                    target_version=item.get("target_version"), action=action,
                    text=text, text_len=len(text))
        receipt = {
            "request_id": item.get("request_id"),
            "target_version": item.get("target_version"),
            "action": action,
            "ok": True,
            "status": "filled" if action == "fill" else "submitted",
            "definite": True,
        }
        if args.result_delay_ms > 0:
            time.sleep(args.result_delay_ms / 1000.0)
        rstatus, rdata = client.post("/result", receipt, "session", client.key_id)
        events.emit(event="result_sent", status=rstatus, ok=(rdata or {}).get("ok"),
                    error=(rdata or {}).get("error"))


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
