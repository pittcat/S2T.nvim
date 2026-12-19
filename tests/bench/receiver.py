#!/usr/bin/env python3
"""Black-box receiver hub benchmark and baseline harness.

Measures hub process RSS/CPU, request rate and delivery latency for the Python
v1 hub (original), the optimized Python hub and the Go hub. The helpers run as
separate OS processes and only supply load; they are not a substitute for real
Claude Code verification.

Example (optimized v2 Python hub):
  python3 tests/bench/receiver.py --backend python --sessions 0 1 10 \
      --warmup-s 60 --duration-s 600 --deliveries 100 --rounds 3 \
      --out /tmp/s2t-bench-python-v2.json

Original v1 baseline (checkout original hub into /tmp/orig_hub.py):
  git show ea0741d:lua/s2t/output/claude_receiver_hub.py > /tmp/orig_hub.py
  python3 tests/bench/receiver.py --original --hub-script /tmp/orig_hub.py \
      --sessions 0 1 10 --warmup-s 60 --duration-s 600 --deliveries 100
"""
from __future__ import annotations

import argparse
import hashlib
import hmac
import http.client
import json
import math
import os
import platform
import secrets
import shutil
import socket
import statistics
import subprocess
import sys
import tempfile
import time
import urllib.parse
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
AGENT = ROOT / "tests" / "fixtures" / "claude_session.py"
AGENT_BENCH = ROOT / "tests" / "fixtures" / "agent_bench.py"


def free_port() -> int:
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def now_ms() -> int:
    return int(time.time() * 1000)


def parse_cputime(text: str) -> float:
    text = text.strip()
    if not text:
        return 0.0
    parts = text.split(":")
    try:
        if len(parts) == 3:
            return int(parts[0]) * 3600 + int(parts[1]) * 60 + float(parts[2])
        if len(parts) == 2:
            return int(parts[0]) * 60 + float(parts[1])
        return float(parts[0])
    except ValueError:
        return 0.0


def process_rss_bytes(pid: int) -> int:
    try:
        out = subprocess.run(["ps", "-o", "rss=", "-p", str(pid)], capture_output=True,
                             text=True, timeout=2).stdout.strip()
        return int(out) * 1024 if out else 0
    except Exception:
        return 0


def process_cpu_seconds(pid: int) -> float:
    try:
        out = subprocess.run(["ps", "-o", "time=", "-p", str(pid)], capture_output=True,
                             text=True, timeout=2).stdout.strip()
        return parse_cputime(out)
    except Exception:
        return 0.0


def process_tree(pid: int) -> list[int]:
    try:
        out = subprocess.run(["ps", "-axo", "pid=,ppid="], capture_output=True,
                             text=True, timeout=2).stdout
    except Exception:
        return [pid]
    children: dict[int, list[int]] = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 2:
            try:
                children.setdefault(int(parts[1]), []).append(int(parts[0]))
            except ValueError:
                pass
    seen = set()
    stack = [pid]
    while stack:
        cur = stack.pop()
        if cur in seen:
            continue
        seen.add(cur)
        stack.extend(children.get(cur, []))
    return sorted(seen)


def tree_rss_bytes(pid: int) -> int:
    total = 0
    for p in process_tree(pid):
        total += process_rss_bytes(p)
    return total


def tree_cpu_seconds(pid: int) -> float:
    return sum(process_cpu_seconds(p) for p in process_tree(pid))


def p95(values: list[float]) -> float | None:
    if not values:
        return None
    ordered = sorted(values)
    rank = max(1, math.ceil(0.95 * len(ordered)))
    return ordered[rank - 1]


def read_json(path: Path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return None


def read_json_text(text: str):
    try:
        return json.loads(text.strip().splitlines()[-1])
    except Exception:
        return None


def http_get_health(port: int, timeout: float = 0.5) -> tuple[int, dict | None]:
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        conn.request("GET", "/health")
        resp = conn.getresponse()
        raw = resp.read()
        data = json.loads(raw.decode("utf-8")) if raw else None
        return resp.status, data
    except Exception:
        return 0, None
    finally:
        try:
            conn.close()
        except Exception:
            pass


def wait_health(port: int, timeout_s: float) -> tuple[bool, float, dict | None]:
    start = time.monotonic()
    while time.monotonic() - start < timeout_s:
        status, data = http_get_health(port, 0.4)
        if status == 200 and data and data.get("service") == "s2t-claude-receiver":
            return True, (time.monotonic() - start) * 1000.0, data
        time.sleep(0.02)
    return False, (time.monotonic() - start) * 1000.0, None


class Bench:
    def __init__(self, args: argparse.Namespace):
        self.args = args
        self.tmp = Path(tempfile.mkdtemp(prefix="s2t-bench-"))
        self.state_file = self.tmp / "claude-receiver.json"
        self.plugin_dir = self.tmp / "plugin"
        self.sessions_dir = self.tmp / "sessions"
        self.sessions_dir.mkdir(parents=True, exist_ok=True)
        self.hub_log = self.tmp / "hub.log"
        self.hub_proc: subprocess.Popen | None = None
        self.agents: list[dict] = []
        self.state: dict = {}
        self.port = 0
        self.protocol = "legacy" if args.original else args.protocol
        self.backend = "python" if args.original else args.backend

    def cleanup(self) -> None:
        for agent in self.agents:
            proc = agent.get("proc")
            if proc and proc.poll() is None:
                proc.terminate()
        for agent in self.agents:
            proc = agent.get("proc")
            if proc and proc.poll() is None:
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    proc.kill()
        if self.hub_proc and self.hub_proc.poll() is None:
            self.hub_proc.terminate()
            try:
                self.hub_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.hub_proc.kill()
        if not self.args.keep:
            shutil.rmtree(self.tmp, ignore_errors=True)
        else:
            print(f"kept {self.tmp}")

    def setup_state(self) -> None:
        self.port = free_port()
        cmd = [
            sys.executable, str(ROOT / "lua" / "s2t" / "output" / "claude_receiver_hub.py"),
            "setup",
            "--state-file", str(self.state_file),
            "--plugin-dir", str(self.plugin_dir),
            "--port", str(self.port),
            "--claude-sessions-dir", str(self.sessions_dir),
        ]
        proc = subprocess.run(cmd, cwd=str(ROOT), capture_output=True, text=True, timeout=20)
        if proc.returncode != 0:
            raise RuntimeError(f"setup failed: {proc.stderr}\n{proc.stdout}")
        self.state = read_json(self.state_file)
        if not self.state:
            raise RuntimeError("state file missing after setup")

    def go_binary_path(self) -> str:
        return self.args.go_binary or str(
            Path.home() / ".local" / "share" / "nvim" / "s2t" / "bin" / "s2t-receiver-hub"
        )

    def setup_agent_secrets(self) -> None:
        """Provision per-agent install secrets through the real setup-agent CLI."""
        if self.backend != "go":
            raise RuntimeError("--mixed requires the Go multi-agent hub backend")
        binary = self.go_binary_path()
        for agent in ("pi", "omp"):
            proc = subprocess.run(
                [binary, "setup-agent", "--state-file", str(self.state_file),
                 "--agent", agent, "--json"],
                cwd=str(ROOT), capture_output=True, text=True, timeout=15,
            )
            if proc.returncode != 0:
                raise RuntimeError(f"setup-agent {agent} failed: {proc.stderr}\n{proc.stdout}")
            parsed = read_json_text(proc.stdout)
            if not parsed or parsed.get("ok") is not True or not parsed.get("secret"):
                raise RuntimeError(f"setup-agent {agent} invalid reply: {proc.stdout}")
        self.state = read_json(self.state_file)
        if not self.state:
            raise RuntimeError("state file missing after setup-agent")

    def start_hub(self) -> float:
        if self.backend == "go":
            binary = self.go_binary_path()
            cmd = [binary, "serve", "--state-file", str(self.state_file), "--managed"]
        else:
            hub_script = self.args.hub_script or str(ROOT / "lua" / "s2t" / "output" / "claude_receiver_hub.py")
            cmd = [sys.executable, hub_script, "serve", "--state-file", str(self.state_file)]
            if not self.args.original:
                cmd.append("--managed")
                if self.protocol == "legacy":
                    cmd.append("--legacy-compat")
        log = self.hub_log.open("w")
        self.hub_proc = subprocess.Popen(cmd, cwd=str(ROOT), stdout=log, stderr=subprocess.STDOUT)
        ok, elapsed_ms, data = wait_health(self.port, 10.0)
        if not ok:
            tail = ""
            try:
                tail = self.hub_log.read_text(encoding="utf-8")[-2000:]
            except Exception:
                pass
            raise RuntimeError(f"hub did not become ready: {cmd}\n{tail}")
        return elapsed_ms

    def session_plan(self, count: int) -> list[str]:
        if not getattr(self.args, "mixed", False):
            return ["claude"] * count
        if count == 0:
            return []
        pi_count = count // 4
        omp_count = count // 4
        claude_count = count - pi_count - omp_count
        plan = ["claude"] * claude_count + ["pi"] * pi_count + ["omp"] * omp_count
        if count == 1:
            plan = ["claude"]
        return plan

    def spawn_agents(self, count: int) -> None:
        self.agents = []
        plan = self.session_plan(count)
        for index, agent_kind in enumerate(plan):
            stats = self.tmp / f"agent-{index}.stats.json"
            session_id = f"bench-session-{index}-{uuid.uuid4().hex[:8]}"
            surface_id = f"bench-surface-{index}-{uuid.uuid4().hex[:8]}"
            workspace_id = f"bench-workspace-{index}"
            env = dict(os.environ)
            env["CMUX_SURFACE_ID"] = surface_id
            env["CMUX_WORKSPACE_ID"] = workspace_id
            if agent_kind == "claude":
                cmd = [
                    sys.executable, str(AGENT),
                    "--url", f"http://127.0.0.1:{self.port}",
                    "--protocol", self.protocol,
                    "--bootstrap-token", self.state.get("bootstrap_token", ""),
                    "--sessions-dir", str(self.sessions_dir),
                    "--session-id", session_id,
                    "--surface-id", surface_id,
                    "--workspace-id", workspace_id,
                    "--stats-file", str(stats),
                ]
                if self.protocol == "v2":
                    cmd += ["--poll-wait-ms", str(self.args.poll_wait_ms)]
            else:
                secret = (self.state.get("agent_secrets") or {}).get(agent_kind, "")
                if not secret:
                    raise RuntimeError(f"missing agent_secrets for {agent_kind}")
                bin_dir = self.tmp / f"bench-bin-{index}-{agent_kind}"
                bin_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
                exec_path = bin_dir / agent_kind
                shutil.copy2(AGENT_BENCH, exec_path)
                os.chmod(exec_path, 0o755)
                env["S2T_AGENT_SECRET"] = secret
                cmd = [
                    str(exec_path),
                    "--agent", agent_kind,
                    "--url", f"http://127.0.0.1:{self.port}",
                    "--session-id", session_id,
                    "--surface-id", surface_id,
                    "--workspace-id", workspace_id,
                    "--stats-file", str(stats),
                    "--poll-wait-ms", str(self.args.poll_wait_ms),
                ]
            proc = subprocess.Popen(cmd, cwd=str(ROOT), env=env, stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL)
            self.agents.append({
                "proc": proc, "stats": stats, "session_id": session_id,
                "surface_id": surface_id, "workspace_id": workspace_id,
                "agent": agent_kind, "secret": env.get("S2T_AGENT_SECRET", ""),
            })
        if count == 0:
            return
        deadline = time.monotonic() + 15.0
        while time.monotonic() < deadline:
            ready = 0
            for agent in self.agents:
                data = read_json(agent["stats"])
                if data and data.get("registered"):
                    if agent["agent"] != "claude" and agent.get("generation") is None:
                        agent["generation"] = data.get("generation")
                    ready += 1
            if ready == count:
                return
            time.sleep(0.05)
        raise RuntimeError("timed out waiting for fake sessions to register")

    def total_polls(self) -> int:
        total = 0
        for agent in self.agents:
            data = read_json(agent["stats"])
            if data:
                total += int(data.get("polls") or 0)
        return total

    def signed_headers(self, method: str, path: str, raw_body: bytes,
                       nonce: str | None = None) -> dict[str, str]:
        secret = str(self.state.get("control_token", ""))
        nonce = nonce or secrets.token_hex(16)
        ts = str(now_ms())
        body_hash = hashlib.sha256(raw_body).hexdigest()
        canonical = "\n".join([
            "s2t-receiver-v2", method.upper(), path, "control", nonce, ts, body_hash,
        ])
        mac = hmac.new(secret.encode("utf-8"), canonical.encode("utf-8"), hashlib.sha256).hexdigest()
        return {
            "Content-Type": "application/json",
            "Connection": "close",
            "X-S2T-Protocol": "2",
            "X-S2T-Role": "control",
            "X-S2T-Nonce": nonce,
            "X-S2T-Ts": ts,
            "X-S2T-Mac": mac,
        }

    def control_request_raw(self, path: str, raw: bytes, headers: dict, timeout_s: float = 4.0):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=timeout_s)
        try:
            conn.request("POST", path, body=raw, headers=headers)
            resp = conn.getresponse()
            body = resp.read()
            data = json.loads(body.decode("utf-8")) if body else None
            return resp.status, data, 0.0
        except Exception:
            return 0, None, 0.0
        finally:
            try:
                conn.close()
            except Exception:
                pass

    def control_request(self, payload: dict, timeout_s: float = 6.0) -> tuple[int, dict | None, float]:
        raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        if self.protocol == "legacy":
            headers = {
                "Content-Type": "application/json",
                "Connection": "close",
                "X-S2T-Control-Token": str(self.state.get("control_token", "")),
            }
        else:
            headers = self.signed_headers("POST", "/request", raw)
        start = time.monotonic()
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=timeout_s)
        try:
            conn.request("POST", "/request", body=raw, headers=headers)
            resp = conn.getresponse()
            body = resp.read()
            elapsed = (time.monotonic() - start) * 1000.0
            data = json.loads(body.decode("utf-8")) if body else None
            return resp.status, data, elapsed
        except Exception:
            return 0, None, (time.monotonic() - start) * 1000.0
        finally:
            try:
                conn.close()
            except Exception:
                pass

    def measure_delivery(self, deliveries_per_action: int) -> dict:
        results = {"fill": [], "submit": []}
        by_agent_errors = []
        errors = []
        if not self.agents or deliveries_per_action <= 0:
            return {"fill": {"n": 0}, "submit": {"n": 0}, "errors": [], "by_agent": {}}
        timeout_ms = 4000
        for action_index, action in enumerate(("fill", "submit")):
            for i in range(deliveries_per_action):
                agent = self.agents[(action_index * deliveries_per_action + i) % len(self.agents)]
                request_id = uuid.uuid4().hex
                target = {
                    "session_id": agent["session_id"],
                    "surface_id": agent["surface_id"],
                    "workspace_id": agent["workspace_id"],
                }
                if agent.get("agent", "claude") != "claude":
                    target["agent"] = agent["agent"]
                    target["generation"] = agent.get("generation")
                payload = {
                    "request_id": request_id,
                    "target_version": i + 1,
                    "action": action,
                    "text": f"bench {action} {i} 中文 payload",
                    "target": target,
                    "timeout_ms": timeout_ms,
                }
                status, data, elapsed = self.control_request(payload, timeout_s=timeout_ms / 1000.0 + 3.0)
                if status != 200 or not data or data.get("request_id") != request_id:
                    errors.append({"action": action, "index": i, "agent": agent.get("agent"),
                                   "status": status,
                                   "error": (data or {}).get("code") or "no_response"})
                    continue
                if data.get("ok") is True and data.get("status") in ("filled", "submitted"):
                    results[action].append((agent.get("agent", "claude"), elapsed))
                else:
                    errors.append({"action": action, "index": i, "agent": agent.get("agent"),
                                   "status": status,
                                   "error": data.get("code") or "rejected"})
        summary = {}
        for action in ("fill", "submit"):
            pairs = results[action]
            values = [elapsed for _, elapsed in pairs]
            summary[action] = {
                "n": len(values),
                "first_ms": round(values[0], 3) if values else None,
                "p50_ms": round(statistics.median(values), 3) if values else None,
                "p95_ms": round(p95(values), 3) if values else None,
                "max_ms": round(max(values), 3) if values else None,
                "min_ms": round(min(values), 3) if values else None,
            }
            per_agent = {}
            for agent_name in sorted(set(name for name, _ in pairs)):
                agent_values = [elapsed for name, elapsed in pairs if name == agent_name]
                per_agent[agent_name] = {
                    "n": len(agent_values),
                    "p50_ms": round(statistics.median(agent_values), 3),
                    "p95_ms": round(p95(agent_values), 3),
                    "max_ms": round(max(agent_values), 3),
                }
            summary.setdefault("by_agent", {})[action] = per_agent
        summary["errors"] = errors
        summary["by_agent_errors"] = by_agent_errors
        summary["losses"] = len(errors)
        return summary

    def run_sessions(self, sessions: int) -> dict:
        # Fresh hub per session-count run.
        self.setup_state()
        if getattr(self.args, "mixed", False):
            self.setup_agent_secrets()
        startup_ms = self.start_hub()
        t_agents = time.monotonic()
        self.spawn_agents(sessions)
        agent_startup_ms = (time.monotonic() - t_agents) * 1000.0
        try:
            # Warmup before idle sampling.
            if self.args.warmup_s > 0:
                time.sleep(self.args.warmup_s)
            idle = self.sample_idle(max(1.0, self.args.duration_s))
            delivery = self.measure_delivery(self.args.deliveries)
            extra = {}
            if self.args.churn_s > 0:
                extra["churn"] = self.measure_churn(self.args.churn_s)
            return {
                "sessions": sessions,
                "protocol": self.protocol,
                "backend": self.backend,
                "original": bool(self.args.original),
                "startup": {
                    "hub_ready_ms": round(startup_ms, 3),
                    "agents_registered_ms": round(agent_startup_ms, 3),
                },
                "idle": idle,
                "delivery": delivery,
                **extra,
            }
        finally:
            self.stop_agents()

    def stop_agents(self) -> None:
        for agent in self.agents:
            proc = agent.get("proc")
            if proc and proc.poll() is None:
                proc.terminate()
        for agent in self.agents:
            proc = agent.get("proc")
            if proc and proc.poll() is None:
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    proc.kill()
        self.agents = []
        if self.hub_proc and self.hub_proc.poll() is None:
            self.hub_proc.terminate()
            try:
                self.hub_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.hub_proc.kill()
        self.hub_proc = None

    def sample_idle(self, duration_s: float) -> dict:
        pid = self.hub_proc.pid if self.hub_proc else 0
        start_polls = self.total_polls()
        start_cpu = tree_cpu_seconds(pid) if pid else 0.0
        start_wall = time.monotonic()
        rss_samples = []
        sample_count = max(1, int(round(duration_s)))
        for _ in range(sample_count):
            time.sleep(duration_s / sample_count)
            if pid:
                rss_samples.append(tree_rss_bytes(pid))
        end_wall = time.monotonic()
        wall = end_wall - start_wall
        end_cpu = tree_cpu_seconds(pid) if pid else 0.0
        end_polls = self.total_polls()
        requests = max(0, end_polls - start_polls)
        cpu_seconds = max(0.0, end_cpu - start_cpu)
        return {
            "wall_s": round(wall, 3),
            "rss_median_bytes": int(statistics.median(rss_samples)) if rss_samples else 0,
            "rss_max_bytes": max(rss_samples) if rss_samples else 0,
            "rss_min_bytes": min(rss_samples) if rss_samples else 0,
            "cpu_seconds": round(cpu_seconds, 4),
            "cpu_percent": round((cpu_seconds / wall) * 100.0, 4) if wall > 0 else 0.0,
            "requests": requests,
            "requests_per_s": round(requests / wall, 4) if wall > 0 else 0.0,
            "polls_per_session_per_s": round(requests / wall / len(self.agents), 4)
            if wall > 0 and self.agents else 0.0,
            "rss_samples": rss_samples,
        }

    def measure_churn(self, churn_s: float) -> dict:
        """Repeatedly open and close short-lived sessions, tracking leaks."""
        pid = self.hub_proc.pid if self.hub_proc else 0
        baseline = read_json(self.tmp / "churn-baseline.json")
        deadline = time.monotonic() + churn_s
        spawned = 0
        rss_series = []
        fd_series = []
        thread_series = []
        sessions_seen = 0
        while time.monotonic() < deadline:
            stats = self.tmp / f"churn-{spawned}.stats.json"
            index = spawned
            session_id = f"churn-session-{index}-{uuid.uuid4().hex[:6]}"
            surface_id = f"churn-surface-{index}-{uuid.uuid4().hex[:6]}"
            cmd = [
                sys.executable, str(AGENT),
                "--url", f"http://127.0.0.1:{self.port}",
                "--protocol", self.protocol,
                "--bootstrap-token", self.state.get("bootstrap_token", ""),
                "--sessions-dir", str(self.sessions_dir),
                "--session-id", session_id,
                "--surface-id", surface_id,
                "--workspace-id", f"churn-ws-{index}",
                "--stats-file", str(stats),
            ]
            if self.protocol == "v2":
                cmd += ["--poll-wait-ms", "1000"]
            else:
                cmd += ["--legacy-poll-interval-ms", "100"]
            env = dict(os.environ)
            env["CMUX_SURFACE_ID"] = surface_id
            env["CMUX_WORKSPACE_ID"] = f"churn-ws-{index}"
            proc = subprocess.Popen(cmd, cwd=str(ROOT), env=env, stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL)
            spawned += 1
            time.sleep(max(0.1, self.args.churn_interval_s))
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    proc.kill()
            if spawned % max(1, int(10 / max(0.1, self.args.churn_interval_s))) == 0:
                rss_series.append(process_rss_bytes(pid))
                try:
                    out = subprocess.run(["lsof", "-p", str(pid)], capture_output=True,
                                         text=True, timeout=2).stdout
                    fd_series.append(max(0, len(out.splitlines()) - 1))
                except Exception:
                    pass
                try:
                    out = subprocess.run(["ps", "-M", "-p", str(pid)], capture_output=True,
                                         text=True, timeout=2).stdout
                    thread_series.append(max(1, len(out.splitlines()) - 1))
                except Exception:
                    pass
        # Wait for cleanup cycles to settle before final status check.
        time.sleep(min(8.0, max(2.0, self.args.churn_settle_s)))
        sessions_after = None
        try:
            raw = b"{}"
            headers = self.signed_headers("POST", "/status", raw)
            if self.protocol == "legacy":
                headers = {"Content-Type": "application/json", "Connection": "close",
                           "X-S2T-Control-Token": str(self.state.get("control_token", ""))}
            status, data, _ = self.control_request_raw("/status", raw, headers)
            if status == 200 and isinstance(data, dict):
                sessions_after = len(data.get("sessions") or [])
        except Exception:
            sessions_after = None
        return {
            "duration_s": churn_s,
            "sessions_after_settle": sessions_after,
            "spawned": spawned,
            "baseline_exists": bool(baseline),
            "rss_series_bytes": rss_series,
            "fd_series": fd_series,
            "thread_series": thread_series,
            "rss_start_bytes": rss_series[0] if rss_series else process_rss_bytes(pid),
            "rss_end_bytes": rss_series[-1] if rss_series else process_rss_bytes(pid),
            "fd_end": fd_series[-1] if fd_series else None,
            "thread_end": thread_series[-1] if thread_series else None,
        }

    def status_sessions(self) -> int | None:
        """Return number of hub sessions via read-only unauthenticated /status? No.

        Only used by tests through authenticated helper; bench keeps unrelated.
        """
        return None


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--backend", choices=["python", "go"], default="python")
    parser.add_argument("--protocol", choices=["legacy", "v2"], default="v2")
    parser.add_argument("--original", action="store_true",
                        help="measure the original v1 Python hub (legacy protocol)")
    parser.add_argument("--hub-script", default=None)
    parser.add_argument("--go-binary", default=None)
    parser.add_argument("--sessions", type=int, nargs="+", default=[10])
    parser.add_argument("--mixed", action="store_true",
                        help="mix Claude and verified Pi/OMP agent sessions (Go backend only; count 10 -> 6 Claude + 2 Pi + 2 OMP)")
    parser.add_argument("--warmup-s", type=float, default=60.0)
    parser.add_argument("--duration-s", type=float, default=600.0)
    parser.add_argument("--deliveries", type=int, default=100,
                        help="deliveries per action (fill and submit separately)")
    parser.add_argument("--poll-wait-ms", type=int, default=12000)
    parser.add_argument("--rounds", type=int, default=1)
    parser.add_argument("--churn-s", type=float, default=0.0)
    parser.add_argument("--churn-interval-s", type=float, default=0.5)
    parser.add_argument("--churn-settle-s", type=float, default=3.0)
    parser.add_argument("--out", default=None)
    parser.add_argument("--keep", action="store_true")
    args = parser.parse_args(argv)
    if args.mixed and (args.backend != "go" or args.original):
        parser.error("--mixed requires --backend go without --original")

    report = {
        "generated_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "environment": {
            "platform": platform.platform(),
            "machine": platform.machine(),
            "python": platform.python_version(),
            "neovim": subprocess.run(["nvim", "--version"], capture_output=True, text=True).stdout.splitlines()[0]
            if shutil.which("nvim") else None,
            "claude": subprocess.run(["claude", "--version"], capture_output=True, text=True).stdout.strip()
            if shutil.which("claude") else None,
            "go": subprocess.run(["go", "version"], capture_output=True, text=True).stdout.strip()
            if shutil.which("go") else None,
            "commit": subprocess.run(["git", "rev-parse", "--short", "HEAD"], cwd=str(ROOT),
                                     capture_output=True, text=True).stdout.strip(),
        },
        "parameters": {
            "backend": args.backend,
            "protocol": args.protocol,
            "original": args.original,
            "hub_script": args.hub_script,
            "go_binary": args.go_binary,
            "warmup_s": args.warmup_s,
            "duration_s": args.duration_s,
            "deliveries_per_action": args.deliveries,
            "poll_wait_ms": args.poll_wait_ms,
            "rounds": args.rounds,
            "churn_s": args.churn_s,
            "mixed": args.mixed,
        },
        "runs": [],
    }
    for round_index in range(args.rounds):
        for sessions in args.sessions:
            bench = Bench(args)
            try:
                result = bench.run_sessions(sessions)
                result["round"] = round_index + 1
                report["runs"].append(result)
                idle = result["idle"]
                fill = result["delivery"].get("fill", {})
                submit = result["delivery"].get("submit", {})
                print(
                    f"round={round_index + 1} sessions={sessions} "
                    f"startup_ms={result['startup']['hub_ready_ms']} "
                    f"rss_med={idle['rss_median_bytes']} rss_max={idle['rss_max_bytes']} "
                    f"cpu%={idle['cpu_percent']} req/s={idle['requests_per_s']} "
                    f"fill_p95={fill.get('p95_ms')} submit_p95={submit.get('p95_ms')} "
                    f"errors={result['delivery'].get('losses', 0)}",
                    flush=True,
                )
            finally:
                bench.cleanup()
    if args.out:
        Path(args.out).write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n",
                                  encoding="utf-8")
        print(f"wrote {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
