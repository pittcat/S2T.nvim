#!/usr/bin/env python3
"""Benchmark/load fixture for a Pi or OMP extension session.

Runs as a real OS process whose command-line basename is pi or omp (the bench
copies this file to a private directory under that name). It only talks to the
local loopback hub: registers with its agent install secret, long-polls, and
replies filled/submitted for every delivered request. It never touches a real
agent, terminal, or prompt file. Stats are written for the benchmark sampler.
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
import time
import urllib.parse

PROTOCOL_VERSION = "2"


def now_ms() -> int:
    return int(time.time() * 1000)


def compact_json(body) -> bytes:
    return json.dumps(body, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def sign_headers(path: str, raw: bytes, role: str, secret: str,
                 key_id: str = "", agent: str = "") -> dict[str, str]:
    nonce = secrets.token_hex(16)
    ts = str(now_ms())
    canonical = "\n".join([
        "s2t-receiver-v2", "POST", path, role, nonce, ts,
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
    if role == "agent":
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


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--agent", choices=["pi", "omp"], required=True)
    parser.add_argument("--url", required=True)
    parser.add_argument("--session-id", required=True)
    parser.add_argument("--surface-id", required=True)
    parser.add_argument("--workspace-id", required=True)
    parser.add_argument("--stats-file", required=True)
    parser.add_argument("--poll-wait-ms", type=int, default=12000)
    args = parser.parse_args(argv)

    parsed = urllib.parse.urlparse(args.url)
    host = parsed.hostname or "127.0.0.1"
    port = parsed.port or 80
    secret = os.environ.get("S2T_AGENT_SECRET", os.environ.get("S2T_AGENT_BENCH_SECRET", ""))
    client_version = "0.73.1" if args.agent == "pi" else "19.7.0"
    stats = {"registered": False, "polls": 0, "agent": args.agent}

    def write_stats():
        tmp = args.stats_file + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(stats, fh)
        os.replace(tmp, args.stats_file)

    def post(path: str, body: dict, role: str, secret_value: str,
             key_id: str = "", timeout: float = 5.0):
        raw = compact_json(body)
        headers = sign_headers(path, raw, role, secret_value, key_id, agent=args.agent)
        return http_post(host, port, path, raw, headers, timeout=timeout)

    creds: dict = {}
    write_stats()
    stopping = {"flag": False}

    def stop(_signum, _frame):
        # Exit immediately even while blocked in a long-poll HTTP read so bench
        # teardown does not wait for the poll timeout per worker.
        os._exit(0)
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)

    while not stopping["flag"]:
        if not creds:
            status, data = post("/agents/register", {
                "session_id": args.session_id,
                "instance_id": f"bench-{os.getpid()}",
                "client_version": client_version,
                "extension_version": "1.1.0",
                "protocol_version": "2",
                "capabilities": {"fill": True, "submit": True},
                "surface_id": args.surface_id,
                "workspace_id": args.workspace_id,
            }, "agent", secret, timeout=4.0)
            if status == 200 and data and data.get("ok") is True:
                creds = {
                    "key_id": data.get("key_id", ""),
                    "session_secret": data.get("session_secret", ""),
                    "generation": data.get("generation"),
                }
                stats["registered"] = True
                stats["generation"] = creds["generation"]
                write_stats()
                backoff = 0.05
            else:
                if status == 403 and (data or {}).get("error") in ("agent_disabled", "agent_not_configured"):
                    break
                time.sleep(min(2.0, 0.15 * (2 ** min(stats["polls"] % 4, 4))))
                continue
            continue

        status, data = post("/poll", {"wait_ms": args.poll_wait_ms}, "session",
                            creds["session_secret"], creds["key_id"],
                            timeout=args.poll_wait_ms / 1000.0 + 5.0)
        stats["polls"] = int(stats.get("polls", 0)) + 1
        write_stats()
        if status == 401:
            creds = {}
            stats["registered"] = False
            write_stats()
            time.sleep(0.2)
            continue
        if status == 409:
            time.sleep(0.05)
            continue
        if status != 200 or not isinstance(data, dict):
            time.sleep(0.05)
            continue
        if data.get("ok") is not True:
            continue
        item = data.get("next")
        if not item:
            continue
        action = item.get("action")
        ok = action in ("fill", "submit")
        body = {
            "request_id": item.get("request_id"),
            "target_version": item.get("target_version"),
            "action": action,
            "ok": ok,
            "status": "filled" if action == "fill" else "submitted",
            "definite": True,
        }
        if not ok:
            body = {
                "request_id": item.get("request_id"),
                "target_version": item.get("target_version"),
                "action": action,
                "ok": False,
                "status": "failed",
                "definite": True,
                "code": "unsupported_action",
            }
        post("/result", body, "session", creds["session_secret"], creds["key_id"], timeout=3.0)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
