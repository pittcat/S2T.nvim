#!/usr/bin/env python3
"""Local loopback receiver hub for S2T.nvim's Claude Code in-session plugin.

Subcommands:
  setup      Generate state file (0600) and render the receiver plugin directory.
  serve      Run the loopback HTTP hub (foreground; use --managed when spawned by Neovim).
  install    One-time user-scope Claude Code plugin installation (local marketplace).
  update     Refresh the rendered plugin and installed copy using current credentials.
  rotate     Rotate bootstrap/control credentials, refresh installed copy, restart advice.
  uninstall  Remove the user-scope plugin/marketplace; keep unrelated settings.
  version    Print protocol/version metadata as JSON.

Design constraints (see docs/claude-receiver-protocol.md):
- Only binds 127.0.0.1; every process is verified through current UID, lsof/ps and the
  Claude interactive session registry.
- Protocol v2 authenticates every control/bootstrap/session request with HMAC-SHA256 over
  a canonical method/path/role/nonce/timestamp/body-hash string. Long-term secrets are
  never sent over the wire; session credentials are short-lived per-session HMAC keys.
- /health answers a random challenge with an HMAC proof keyed by the control secret so a
  manager can verify instance identity without transmitting the secret.
- Text and tokens are never written to logs or process arguments of the hub.
"""
from __future__ import annotations

import argparse
import errno
import fcntl
import hashlib
import hmac
import json
import os
import re
import secrets
import select
import shutil
import signal
import socket
import stat
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

SERVICE = "s2t-claude-receiver"
PROTOCOL_VERSION = 2
HUB_VERSION = "2.1.0"
HUB_CAPABILITIES = ["signed_auth", "long_poll", "drain", "challenge", "tmux_v1"]
TEMPLATE_VERSION = "0.4.1"
MAX_BODY_BYTES = 2 * 1024 * 1024

DEFAULT_SERVER_WAIT_MAX_MS = 15000
DEFAULT_CLIENT_DEADLINE_MS = 18000
DEFAULT_SESSION_EXPIRY_MS = 30000
DEFAULT_CREDENTIAL_TTL_MS = 300000
DEFAULT_AUTH_SKEW_MS = 30000
DEFAULT_CLEANUP_INTERVAL_S = 1.0

NONCE_RE = re.compile(r"^[A-Za-z0-9_-]{8,128}$")
CHALLENGE_RE = re.compile(r"^[A-Za-z0-9_-]{8,128}$")
HEX_RE = re.compile(r"^[0-9a-fA-F]{16,256}$")


def default_data_dir() -> Path:
    xdg = os.environ.get("XDG_DATA_HOME")
    base = Path(xdg) / "nvim" if xdg else Path.home() / ".local" / "share" / "nvim"
    return base / "s2t"


def default_state_file() -> Path:
    return default_data_dir() / "claude-receiver.json"


def default_plugin_dir() -> Path:
    return default_data_dir() / "claude-receiver-plugin"


def default_marketplace_dir(state_path: Path) -> Path:
    return state_path.parent / "claude-receiver-marketplace"


def template_dir() -> Path:
    return Path(__file__).resolve().with_name("claude_plugin")


def normalize_state_path(state_file: str | None) -> Path:
    path = Path(state_file).expanduser() if state_file else default_state_file()
    return path.resolve(strict=False)


def lock_paths(state_path: Path) -> tuple[Path, Path]:
    return (
        state_path.with_name(state_path.name + ".init.lock"),
        state_path.with_name(state_path.name + ".serve.lock"),
    )


def runtime_path(state_path: Path) -> Path:
    return state_path.with_name(state_path.name + ".runtime.json")


def write_private(path: Path, content: str | bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(path.parent, 0o700)
    except OSError:
        pass
    tmp = path.with_name(path.name + ".tmp." + secrets.token_hex(4))
    data = content.encode("utf-8") if isinstance(content, str) else content
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
        os.chmod(path, 0o600)
    finally:
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass


class FileLock:
    def __init__(self, path: Path):
        self.path = path
        self.fd: int | None = None

    def try_acquire(self) -> bool:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(self.path.parent, 0o700)
        except OSError:
            pass
        fd = os.open(self.path, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            os.chmod(self.path, 0o600)
        except OSError:
            pass
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            os.close(fd)
            return False
        self.fd = fd
        try:
            os.ftruncate(fd, 0)
            os.write(fd, f"pid={os.getpid()}\n".encode())
            os.fsync(fd)
        except OSError:
            pass
        return True

    def release(self) -> None:
        if self.fd is not None:
            try:
                fcntl.flock(self.fd, fcntl.LOCK_UN)
            except OSError:
                pass
            try:
                os.close(self.fd)
            except OSError:
                pass
            self.fd = None


def file_private_ok(path: Path) -> tuple[bool, str | None]:
    try:
        st = path.lstat()
    except FileNotFoundError:
        return False, "missing"
    except OSError as exc:
        return False, f"stat_failed:{exc}"
    if os.path.islink(path):
        return False, "symlink_not_allowed"
    if st.st_uid != os.getuid():
        return False, "not_owned_by_current_user"
    if st.st_mode & 0o077:
        return False, "world_or_group_accessible"
    return True, None


def dir_private_ok(path: Path) -> tuple[bool, str | None]:
    try:
        st = path.lstat()
    except FileNotFoundError:
        return False, "missing"
    except OSError as exc:
        return False, f"stat_failed:{exc}"
    if os.path.islink(path):
        return False, "symlink_not_allowed"
    if st.st_uid != os.getuid():
        return False, "not_owned_by_current_user"
    if st.st_mode & 0o077:
        return False, "world_or_group_accessible"
    return True, None


def verify_private_tree(root: Path) -> tuple[bool, str | None]:
    ok, reason = dir_private_ok(root)
    if not ok:
        return False, f"{root}: {reason}"
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        base = Path(dirpath)
        for name in dirnames:
            p = base / name
            ok, reason = dir_private_ok(p)
            if not ok:
                return False, f"{p}: {reason}"
        for name in filenames:
            p = base / name
            ok, reason = file_private_ok(p)
            if not ok:
                return False, f"{p}: {reason}"
    return True, None


def enforce_private_tree(root: Path) -> tuple[bool, str | None]:
    try:
        if root.is_symlink() or not root.is_dir():
            return False, f"{root}: not_a_regular_directory"
        os.chmod(root, 0o700)
        for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
            base = Path(dirpath)
            for name in list(dirnames):
                p = base / name
                if p.is_symlink():
                    return False, f"{p}: symlink_not_allowed"
                os.chmod(p, 0o700)
            for name in filenames:
                p = base / name
                if p.is_symlink():
                    return False, f"{p}: symlink_not_allowed"
                os.chmod(p, 0o600)
    except OSError as exc:
        return False, f"chmod_failed:{exc}"
    return verify_private_tree(root)


# ---------- protocol crypto ----------
def body_sha256(raw: bytes) -> str:
    return hashlib.sha256(raw).hexdigest()


def auth_canonical(method: str, path: str, role: str, nonce: str, ts: str, raw: bytes) -> str:
    return "\n".join([
        "s2t-receiver-v2", method.upper(), path, role, nonce, ts, body_sha256(raw),
    ])


def auth_mac(secret: str, method: str, path: str, role: str, nonce: str, ts: str, raw: bytes) -> str:
    canonical = auth_canonical(method, path, role, nonce, ts, raw)
    return hmac.new(secret.encode("utf-8"), canonical.encode("utf-8"), hashlib.sha256).hexdigest()


def health_proof(secret: str, challenge: str) -> str:
    msg = ("s2t-health-v2\n" + challenge).encode("utf-8")
    return hmac.new(secret.encode("utf-8"), msg, hashlib.sha256).hexdigest()


def conn_proof(secret: str, challenge: str) -> str:
    msg = ("s2t-conn-v2\n" + challenge).encode("utf-8")
    return hmac.new(secret.encode("utf-8"), msg, hashlib.sha256).hexdigest()


def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def ps_run(args: list[str], timeout: float = 1.5) -> str:
    # ps -o lstart= output depends on locale; force C so identity strings match
    # the Go Hub, Neovim and remote helpers regardless of the caller's locale.
    env = {**os.environ, "LC_ALL": "C", "LC_TIME": "C", "LANG": "C"}
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=timeout, env=env).stdout
    except Exception:
        return ""


def pid_uid(pid: int) -> int | None:
    out = ps_run(["/bin/ps", "-o", "uid=", "-p", str(pid)]).strip()
    try:
        return int(out) if out else None
    except ValueError:
        return None


def ps_env_identity(pid: int) -> dict:
    """Return only the cmux identity environment values, never other env."""
    if sys.platform == "darwin":
        out = ps_run(["/bin/ps", "-E", "-ww", "-p", str(pid)], timeout=1.5)
    else:
        out = ps_run(["/bin/ps", "eww", "-p", str(pid)], timeout=1.5)
    wanted = {
        "CMUX_TUI_TERMINAL_ID", "CMUX_SURFACE_ID", "CMUX_WORKSPACE_ID",
        "CMUX_TAB_ID", "TMUX", "TMUX_PANE",
    }
    found = {}
    for token in out.split():
        key, sep, value = token.partition("=")
        if sep and key in wanted:
            found[key] = value
    return found


def cmux_surface_id(env: dict) -> str:
    """Prefer the cmux 2.x terminal id when present; fall back to classic surface id."""
    return env.get("CMUX_TUI_TERMINAL_ID") or env.get("CMUX_SURFACE_ID") or ""


def parent_pid(pid: int) -> int | None:
    out = ps_run(["/bin/ps", "-o", "ppid=", "-p", str(pid)]).strip()
    try:
        return int(out) if out else None
    except ValueError:
        return None


def lsof_client_pids(client_port: int) -> list[int]:
    lsof = shutil.which("lsof") or "/usr/sbin/lsof"
    out = ps_run(
        [lsof, "-nP", "-iTCP:" + str(client_port), "-sTCP:ESTABLISHED", "-Fpcu"],
        timeout=1.5,
    )
    records = []
    current: dict = {}
    for line in out.splitlines():
        if not line:
            continue
        kind, value = line[0], line[1:]
        if kind == "p":
            if current.get("pid") is not None:
                records.append(current)
            try:
                current = {"pid": int(value)}
            except ValueError:
                current = {}
        elif kind == "u":
            try:
                current["uid"] = int(value)
            except ValueError:
                current["uid"] = None
        elif kind == "c":
            current["cmd"] = value
    if current.get("pid") is not None:
        records.append(current)
    uid = os.getuid()
    my_pid = os.getpid()
    return [
        r["pid"] for r in records
        if r.get("pid") not in (None, my_pid) and r.get("uid") in (None, uid)
    ]


def process_start_id(pid: int) -> str:
    if not isinstance(pid, int) or pid <= 0:
        return ""
    out = ps_run(["/bin/ps", "-o", "lstart=", "-p", str(pid)]).strip()
    return " ".join(out.split()) if out else ""


def normalize_pane_tty(raw: str) -> str:
    value = (raw or "").strip()
    if not value or value in ("?", "??", "-"):
        return ""
    if value.startswith("/dev/"):
        return value
    if value.startswith("pts/"):
        return "/dev/" + value
    if value.startswith("tty") or value.startswith("ttys"):
        return "/dev/" + value
    return ""


def process_tty(pid: int) -> str:
    if not isinstance(pid, int) or pid <= 0:
        return ""
    out = ps_run(["/bin/ps", "-o", "tty=", "-p", str(pid)]).strip()
    return normalize_pane_tty(out)


def _ps_int_field(pid: int, field: str) -> int | None:
    if not isinstance(pid, int) or pid <= 0:
        return None
    out = ps_run(["/bin/ps", "-o", field + "=", "-p", str(pid)]).strip()
    try:
        value = int(out) if out else 0
    except ValueError:
        return None
    return value if value > 0 else None


def process_pgid(pid: int) -> int | None:
    return _ps_int_field(pid, "pgid")


def process_tpgid(pid: int) -> int | None:
    return _ps_int_field(pid, "tpgid")


def tmux_binary() -> str:
    override = os.environ.get("S2T_TMUX_BIN")
    if override and os.path.isfile(override):
        return override
    found = shutil.which("tmux")
    if found:
        return found
    for candidate in ("/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"):
        if os.path.isfile(candidate):
            return candidate
    return ""


def validate_tmux_socket(path: str) -> tuple[bool, str | None]:
    if not isinstance(path, str) or not path or len(path) > 256:
        return False, "invalid_socket"
    if any(ord(ch) < 32 for ch in path) or not os.path.isabs(path):
        return False, "invalid_socket"
    try:
        st = os.lstat(path)
    except OSError:
        return False, "socket_missing"
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISSOCK(st.st_mode):
        return False, "socket_insecure"
    if st.st_uid != os.getuid():
        return False, "socket_not_owned"
    return True, None


def run_tmux(binary: str, socket_path: str, args: list[str], timeout: float = 1.5) -> str | None:
    try:
        proc = subprocess.run(
            [binary, "-S", socket_path, *args],
            capture_output=True, text=True, timeout=timeout,
        )
    except Exception:
        return None
    if proc.returncode != 0:
        return None
    return proc.stdout


def verify_tmux_location(agent_pid: int, reported: dict) -> tuple[bool, str | None, dict | None, dict | None]:
    """Verify a tmux target identity using live process + tmux observation.

    Environment variables are used only to locate a candidate server; the pane
    TTY, foreground process group, process ancestry and server generation are
    all re-checked from the OS and tmux itself. Unobservable, ambiguous or
    cross-generation identities are rejected.
    """
    if not isinstance(agent_pid, int) or not pid_alive(agent_pid) or pid_uid(agent_pid) != os.getuid():
        return False, "identity_unavailable", None, None
    if not isinstance(reported, dict) or reported.get("type") != "tmux":
        return False, "invalid_location", None, None
    pane_id = str(reported.get("pane_id") or "")
    if not re.match(r"^%\d+$", pane_id):
        return False, "invalid_location", None, None
    socket_path = str(reported.get("socket") or "")
    ok, reason = validate_tmux_socket(socket_path)
    if not ok:
        return False, reason, None, None
    env = ps_env_identity(agent_pid)
    env_socket = None
    env_server_pid = None
    tmux_env = env.get("TMUX") or ""
    parts = tmux_env.split(",")
    if len(parts) >= 3:
        env_socket = parts[0]
        try:
            env_server_pid = int(parts[1])
        except ValueError:
            env_server_pid = None
    if env_socket and env_socket != socket_path:
        return False, "location_mismatch", None, None
    if env.get("TMUX_PANE") and env.get("TMUX_PANE") != pane_id:
        return False, "location_mismatch", None, None
    server_pid = reported.get("server_pid")
    if isinstance(server_pid, bool) or not isinstance(server_pid, int) or server_pid <= 0:
        server_pid = env_server_pid
    if isinstance(server_pid, bool) or not isinstance(server_pid, int) or server_pid <= 0:
        return False, "server_unobservable", None, None
    if env_server_pid and env_server_pid != server_pid:
        return False, "location_mismatch", None, None
    if not pid_alive(server_pid) or pid_uid(server_pid) != os.getuid():
        return False, "server_unavailable", None, None
    server_start = process_start_id(server_pid)
    if not server_start:
        return False, "server_unobservable", None, None
    reported_start = reported.get("server_start")
    if reported_start and reported_start != server_start:
        return False, "identity_changed", None, None
    binary = tmux_binary()
    if not binary:
        return False, "tmux_unavailable", None, None
    out = run_tmux(binary, socket_path, ["display-message", "-p", "#{pid}"])
    if out is None:
        return False, "tmux_unavailable", None, None
    try:
        observed_server = int(out.strip().splitlines()[0].strip())
    except Exception:
        return False, "tmux_unavailable", None, None
    if observed_server != server_pid:
        return False, "server_mismatch", None, None
    out = run_tmux(binary, socket_path, [
        "list-panes", "-a", "-F",
        "#{pane_id}\t#{pane_tty}\t#{session_id}\t#{window_id}\t#{pane_pid}",
    ])
    if out is None:
        return False, "tmux_unavailable", None, None
    panes = []
    for line in out.splitlines():
        cols = line.split("\t")
        if len(cols) == 5:
            panes.append(cols)
    agent_tty = process_tty(agent_pid)
    if not agent_tty:
        return False, "tty_unobservable", None, None
    matches = [pane for pane in panes if normalize_pane_tty(pane[1]) == agent_tty]
    if not matches:
        return False, "pane_not_found", None, None
    if len(matches) > 1:
        return False, "ambiguous_pane", None, None
    pane = matches[0]
    if pane[0] != pane_id:
        return False, "pane_mismatch", None, None
    observed_tmux_session = pane[2]
    observed_window = pane[3]
    if reported.get("tmux_session_id") and reported.get("tmux_session_id") != observed_tmux_session:
        return False, "location_mismatch", None, None
    if reported.get("window_id") and reported.get("window_id") != observed_window:
        return False, "location_mismatch", None, None
    try:
        pane_pid = int(pane[4])
    except ValueError:
        return False, "pane_unobservable", None, None
    ancestors = []
    probe = agent_pid
    seen = set()
    while probe and probe > 1 and probe not in seen and len(seen) < 10:
        seen.add(probe)
        ancestors.append(probe)
        if probe == pane_pid:
            break
        probe = parent_pid(probe)
    if pane_pid not in ancestors:
        return False, "ancestry_mismatch", None, None
    tpgid = process_tpgid(pane_pid)
    agent_pgid = process_pgid(agent_pid)
    if not tpgid or not agent_pgid:
        return False, "foreground_unobservable", None, None
    # The agent must belong to the pane's foreground process group (directly or
    # as a descendant of the foreground group leader). A shell prompt taking
    # over the pane changes tpgid and is rejected.
    if agent_pgid != tpgid and tpgid not in ancestors:
        return False, "not_foreground", None, None
    agent_start = process_start_id(agent_pid)
    if not agent_start:
        return False, "identity_unavailable", None, None
    location = {
        "type": "tmux",
        "pane_id": pane[0],
        "tmux_session_id": observed_tmux_session,
        "window_id": observed_window,
        "pane_tty": agent_tty,
        "socket": socket_path,
        "server_pid": server_pid,
        "server_start": server_start,
    }
    check = {
        "agent_pid": agent_pid,
        "agent_start": agent_start,
        "pane_pid": pane_pid,
        "agent_pgid": agent_pgid,
        "tpgid": tpgid,
    }
    return True, None, location, check


def cleanup_leftover_temp_files(state_path: Path) -> None:
    """Remove only abandoned temp files created by write_private in parent dir."""
    try:
        for pattern in (state_path.name + ".tmp.*",):
            for p in state_path.parent.glob(pattern):
                try:
                    age = time.time() - p.stat().st_mtime
                    if age > 300:
                        p.unlink()
                except OSError:
                    pass
    except OSError:
        pass


# ---------- setup / render ----------
def marker_owned(plugin_dir: Path) -> bool:
    marker = plugin_dir / ".claude-plugin" / "plugin.json"
    if marker.is_file():
        try:
            text = marker.read_text(encoding="utf-8")
            return "s2t-claude-receiver" in text
        except OSError:
            return False
    return False


def read_state_for_setup(state_path: Path, rotate: bool) -> dict:
    if not state_path.exists():
        return {}
    ok, reason = file_private_ok(state_path)
    if not ok and reason not in ("missing",):
        # Existing state permissions are unsafe; refuse unless caller rotates.
        if not rotate:
            raise ValueError(f"insecure_state_file:{reason}")
    try:
        data = json.loads(state_path.read_text(encoding="utf-8"))
    except Exception as exc:
        if rotate:
            return {}
        raise ValueError(f"state_corrupt:{exc}") from exc
    if not isinstance(data, dict):
        if rotate:
            return {}
        raise ValueError("state_corrupt:not_object")
    return data


def render_plugin_tree(src: Path, dst: Path, url: str, bootstrap_token: str) -> None:
    if not src.is_dir():
        raise ValueError(f"missing_plugin_template:{src}")
    if dst.exists():
        if dst.is_symlink() or not dst.is_dir():
            raise ValueError(f"refusing_to_overwrite_non_directory:{dst}")
        if any(dst.iterdir()) and not marker_owned(dst):
            raise ValueError(f"refusing_to_overwrite_non_owned_directory:{dst}")
        shutil.rmtree(dst)
    dst.mkdir(parents=True, exist_ok=True)
    os.chmod(dst, 0o700)
    for root, dirs, files in os.walk(src):
        rel = Path(root).relative_to(src)
        dst_root = dst / rel
        dst_root.mkdir(parents=True, exist_ok=True)
        os.chmod(dst_root, 0o700)
        for name in files:
            src_file = Path(root) / name
            dst_file = dst_root / name
            if src_file.suffix in (".js", ".json", ".md"):
                text = src_file.read_text(encoding="utf-8")
                if name == "receiver.js":
                    text = text.replace("__S2T_HUB_URL__", url)
                    text = text.replace("__S2T_BOOTSTRAP_TOKEN__", bootstrap_token)
                    text = text.replace("__S2T_TEMPLATE_VERSION__", TEMPLATE_VERSION)
                write_private(dst_file, text)
            else:
                data = src_file.read_bytes()
                write_private(dst_file, data)
    marker = {
        "owned_by": "s2t-claude-receiver",
        "template_version": TEMPLATE_VERSION,
        "protocol": PROTOCOL_VERSION,
        "rendered_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
    }
    write_private(dst / ".s2t-install.json", json.dumps(marker, indent=2) + "\n")
    ok, reason = verify_private_tree(dst)
    if not ok:
        raise ValueError(f"insecure_plugin_permissions:{reason}")


def state_with_defaults(base: dict, port: int, bootstrap_token: str, control_token: str,
                        instance_id: str) -> dict:
    new_state = {
        "protocol": PROTOCOL_VERSION,
        "hub_version": HUB_VERSION,
        "plugin_template_version": TEMPLATE_VERSION,
        "instance_id": instance_id,
        "port": int(port),
        "url": f"http://127.0.0.1:{int(port)}",
        "bootstrap_token": bootstrap_token,
        "control_token": control_token,
    }
    for key in (
        "claude_sessions_dir",
        "server_wait_max_ms",
        "client_deadline_ms",
        "session_expiry_ms",
        "credential_ttl_ms",
        "auth_skew_ms",
        "cleanup_interval_ms",
    ):
        if key in base:
            new_state[key] = base[key]
    # Claude plugin setup/update/rotate must not drop Pi/OMP install secrets;
    # those are owned by Go setup-agent and survive Claude credential changes.
    if isinstance(base.get("agent_secrets"), dict) and base["agent_secrets"]:
        new_state["agent_secrets"] = dict(base["agent_secrets"])
    if "claude_sessions_dir" in base:
        new_state["claude_sessions_dir"] = base["claude_sessions_dir"]
    elif "S2T_CLAUDE_SESSIONS_DIR" in os.environ:
        new_state["claude_sessions_dir"] = os.environ["S2T_CLAUDE_SESSIONS_DIR"]
    return new_state


def setup_state(args: argparse.Namespace, *, acquire_lock: bool = True) -> tuple[int, dict | str]:
    state_path = normalize_state_path(args.state_file)
    plugin_dir = Path(args.plugin_dir).expanduser() if getattr(args, "plugin_dir", None) else (
        default_plugin_dir() if not args.state_file else state_path.parent / "claude-receiver-plugin"
    )
    init_lock = FileLock(lock_paths(state_path)[0])
    if acquire_lock:
        deadline = time.monotonic() + 5.0
        while not init_lock.try_acquire():
            if time.monotonic() > deadline:
                return 2, "lock_timeout:init"
            time.sleep(0.02)
    try:
        try:
            state = read_state_for_setup(state_path, bool(getattr(args, "rotate", False)))
        except ValueError as exc:
            return 2, str(exc)
        if getattr(args, "rotate", False):
            state = {k: v for k, v in state.items() if k in ("claude_sessions_dir", "agent_secrets")}
        port = int(getattr(args, "port", None) or state.get("port") or 39271)
        bootstrap_token = state.get("bootstrap_token") or secrets.token_hex(24)
        control_token = state.get("control_token") or secrets.token_hex(24)
        instance_id = state.get("instance_id") or secrets.token_hex(12)
        new_state = state_with_defaults(state, port, bootstrap_token, control_token, instance_id)
        if getattr(args, "claude_sessions_dir", None):
            new_state["claude_sessions_dir"] = str(Path(args.claude_sessions_dir).expanduser())
        try:
            write_private(state_path, json.dumps(new_state, indent=2) + "\n")
        except OSError as exc:
            return 2, f"state_write_failed:{exc}"
        ok, reason = file_private_ok(state_path)
        if not ok:
            return 2, f"insecure_state_file:{reason}"
        dir_ok, dir_reason = dir_private_ok(state_path.parent)
        if not dir_ok:
            return 2, f"insecure_state_directory:{dir_reason}"
        if getattr(args, "skip_plugin", False):
            return 0, {
                "state_file": str(state_path),
                "plugin_dir": None,
                "url": new_state["url"],
                "state": new_state,
            }
        try:
            render_plugin_tree(template_dir(), plugin_dir, new_state["url"], bootstrap_token)
        except (ValueError, OSError) as exc:
            return 2, str(exc)
        return 0, {
            "state_file": str(state_path),
            "plugin_dir": str(plugin_dir),
            "url": new_state["url"],
            "state": new_state,
        }
    finally:
        if acquire_lock:
            init_lock.release()


def cmd_setup(args: argparse.Namespace) -> int:
    code, result = setup_state(args)
    if code != 0:
        print(f"FAIL {result}", file=sys.stderr)
        return code
    assert isinstance(result, dict)
    print(f"STATE {result['state_file']}")
    if result.get("plugin_dir"):
        print(f"PLUGIN {result['plugin_dir']}")
    print(f"URL {result['url']}")
    return 0


# ---------- Claude CLI marketplace helpers ----------
def claude_env(args: argparse.Namespace) -> dict:
    env = dict(os.environ)
    cfg_dir = getattr(args, "claude_config_dir", None)
    if cfg_dir:
        env["CLAUDE_CONFIG_DIR"] = str(Path(cfg_dir).expanduser())
    return env


def claude_cli(args: argparse.Namespace) -> str:
    return getattr(args, "claude_cli", None) or os.environ.get("S2T_CLAUDE_CLI") or "claude"


def run_claude(args: argparse.Namespace, cli_args: list[str], timeout: float = 90.0) -> tuple[int, dict | None, str]:
    cmd = [claude_cli(args)] + cli_args
    try:
        proc = subprocess.run(cmd, env=claude_env(args), capture_output=True, text=True,
                              timeout=timeout)
    except FileNotFoundError:
        return 127, None, f"claude CLI not found: {cmd[0]}"
    except subprocess.TimeoutExpired:
        return 124, None, "claude CLI timed out"
    parsed = None
    lines = [line.strip() for line in (proc.stdout or "").splitlines() if line.strip()]
    for line in reversed(lines):
        try:
            obj = json.loads(line)
            if isinstance(obj, dict):
                parsed = obj
                break
        except Exception:
            continue
    if parsed is None and lines:
        try:
            obj = json.loads(proc.stdout)
            if isinstance(obj, (dict, list)):
                parsed = obj if isinstance(obj, dict) else {"items": obj}
        except Exception:
            parsed = None
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout or "").strip()
        return proc.returncode, parsed, detail[-2000:]
    return 0, parsed, (proc.stderr or "").strip()[-2000:]


def marketplace_manifest() -> dict:
    return {
        "name": "s2t-local",
        "owner": {"name": "S2T.nvim"},
        "plugins": [
            {
                "name": "s2t-claude-receiver",
                "source": "./plugins/s2t-claude-receiver",
                "description": "S2T.nvim local Claude Code session receiver (loopback only)",
                "version": TEMPLATE_VERSION,
            }
        ],
    }


def build_marketplace(market_dir: Path, url: str, bootstrap_token: str) -> None:
    if market_dir.exists():
        if market_dir.is_symlink() or not market_dir.is_dir():
            raise ValueError(f"refusing_to_overwrite_non_directory:{market_dir}")
        marker = market_dir / ".s2t-install.json"
        if any(market_dir.iterdir()) and not marker.is_file():
            raise ValueError(f"refusing_to_overwrite_non_owned_directory:{market_dir}")
        shutil.rmtree(market_dir)
    market_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(market_dir, 0o700)
    manifest_dir = market_dir / ".claude-plugin"
    manifest_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(manifest_dir, 0o700)
    write_private(manifest_dir / "marketplace.json", json.dumps(marketplace_manifest(), indent=2) + "\n")
    plugin_src_dst = market_dir / "plugins" / "s2t-claude-receiver"
    (market_dir / "plugins").mkdir(parents=True, exist_ok=True)
    os.chmod(market_dir / "plugins", 0o700)
    render_plugin_tree(template_dir(), plugin_src_dst, url, bootstrap_token)
    marker = {
        "owned_by": "s2t-claude-receiver",
        "template_version": TEMPLATE_VERSION,
        "state_instance_id": None,
        "created_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
    }
    write_private(market_dir / ".s2t-install.json", json.dumps(marker, indent=2) + "\n")
    ok, reason = verify_private_tree(market_dir)
    if not ok:
        raise ValueError(f"insecure_marketplace_permissions:{reason}")


def installed_plugin_info(args: argparse.Namespace) -> tuple[dict | None, str | None, str]:
    code, parsed, detail = run_claude(args, ["plugin", "list", "--json"], timeout=60)
    if code != 0:
        return None, f"plugin_list_failed:{detail or code}", detail
    items = []
    if isinstance(parsed, dict):
        if isinstance(parsed.get("plugins"), list):
            items = parsed["plugins"]
        elif isinstance(parsed.get("items"), list):
            items = parsed["items"]
    elif isinstance(parsed, list):
        items = parsed
    for item in items:
        if isinstance(item, dict) and item.get("id") == "s2t-claude-receiver@s2t-local":
            return item, None, detail
    return None, None, detail


def marketplace_listed(args: argparse.Namespace) -> tuple[bool, dict | None, str]:
    code, parsed, detail = run_claude(args, ["plugin", "marketplace", "list", "--json"], timeout=60)
    if code != 0:
        return False, None, detail or f"exit={code}"
    entries = []
    if isinstance(parsed, list):
        entries = parsed
    elif isinstance(parsed, dict):
        for key in ("marketplaces", "items", "entries"):
            if isinstance(parsed.get(key), list):
                entries = parsed[key]
                break
        if not entries and parsed.get("name") == "s2t-local":
            entries = [parsed]
    for item in entries:
        if isinstance(item, dict) and (item.get("name") == "s2t-local" or item.get("id") == "s2t-local"):
            return True, item, detail
    if "s2t-local" in (detail or ""):
        return True, None, detail
    return False, None, detail


def secure_installed_copy(install_path: Path) -> tuple[bool, str | None]:
    if not install_path or not str(install_path):
        return False, "install_path_missing"
    path = Path(install_path)
    if path.is_symlink() or not path.is_dir():
        return False, f"install_path_not_directory:{path}"
    ok, reason = enforce_private_tree(path)
    if not ok:
        return False, reason
    return True, None


def install_or_update(args: argparse.Namespace, *, rotate: bool = False) -> tuple[int, dict | str]:
    """Render state/marketplace, install/refresh user-scope plugin, verify permissions."""
    if rotate:
        args.rotate = True
    if not getattr(args, "plugin_dir", None):
        # User-scope install builds its own marketplace copy; do not create an extra
        # manual --plugin-dir rendering beside the state file unless requested.
        args.skip_plugin = True
    code, result = setup_state(args, acquire_lock=True)
    if code != 0:
        return code, result
    assert isinstance(result, dict)
    state_path = Path(result["state_file"])
    state = result["state"]
    market_dir = Path(args.marketplace_dir).expanduser() if getattr(args, "marketplace_dir", None) else default_marketplace_dir(state_path)
    try:
        build_marketplace(market_dir, state["url"], state["bootstrap_token"])
    except (ValueError, OSError) as exc:
        return 2, str(exc)
    cli = claude_cli(args)
    if shutil.which(cli) is None and not Path(cli).exists():
        return 127, f"claude_cli_missing:{cli}"
    # Static validation catches invalid function-hook module shapes before installing.
    mkt_plugin = market_dir / "plugins" / "s2t-claude-receiver"
    vcode, vparsed, vdetail = run_claude(args, ["plugin", "validate", str(mkt_plugin), "--json"], timeout=60)
    if vcode != 0 or not isinstance(vparsed, dict) or vparsed.get("success") is not True:
        error_text = ""
        if isinstance(vparsed, dict):
            try:
                for item in vparsed.get("contents", []):
                    for err in item.get("errors", []) or []:
                        error_text += str(err.get("message", ""))[:300] + "; "
            except Exception:
                pass
        return 2, f"plugin_validate_failed:{error_text or vdetail or 'invalid hook module'}"
    # Add/refresh the local marketplace declaration in user scope.
    listed_before, _, _ = marketplace_listed(args)
    market_preexisting = market_dir.exists()
    added_market = False
    if not listed_before:
        code, parsed, detail = run_claude(
            args, ["plugin", "marketplace", "add", str(market_dir), "--scope", "user", "--json"]
        )
        if code != 0:
            return 2, f"marketplace_add_failed:{detail or (parsed or {})}"
        added_market = True
    else:
        code, parsed, detail = run_claude(args, ["plugin", "marketplace", "update", "s2t-local", "--json"])
        if code != 0:
            # Re-add if update cannot refresh a removed local source.
            code2, parsed2, detail2 = run_claude(
                args, ["plugin", "marketplace", "add", str(market_dir), "--scope", "user", "--json"]
            )
            if code2 != 0:
                return 2, f"marketplace_refresh_failed:{detail or detail2}"

    def rollback_new_marketplace() -> None:
        if added_market:
            run_claude(args, ["plugin", "marketplace", "remove", "s2t-local", "--json"])
            if not market_preexisting and market_dir.exists():
                marker = market_dir / ".s2t-install.json"
                if marker.is_file():
                    try:
                        shutil.rmtree(market_dir)
                    except OSError:
                        pass

    info, err, detail = installed_plugin_info(args)
    refreshed = False
    if info is None and err is None:
        code, parsed, detail = run_claude(
            args, ["plugin", "install", "s2t-claude-receiver@s2t-local", "--scope", "user", "--json"]
        )
        if code != 0:
            rollback_new_marketplace()
            return 2, f"plugin_install_failed:{detail or (parsed or {})}"
        refreshed = True
    elif info is not None:
        # Force a clean refresh of the installed copy so credential/rotation/template
        # changes are reflected even when the version string is unchanged.
        run_claude(args, ["plugin", "uninstall", "s2t-claude-receiver", "--scope", "user", "--json"])
        code, parsed, detail = run_claude(
            args, ["plugin", "install", "s2t-claude-receiver@s2t-local", "--scope", "user", "--json"]
        )
        if code != 0:
            rollback_new_marketplace()
            return 2, f"plugin_refresh_failed:{detail or (parsed or {})}"
        refreshed = True
    else:
        rollback_new_marketplace()
        return 2, f"plugin_list_unavailable:{err}"
    info, err, detail = installed_plugin_info(args)
    if info is None:
        return 2, f"installed_plugin_not_visible:{err or detail}"
    install_path = info.get("installPath") or info.get("install_path")
    if not install_path:
        # Fall back to installed_plugins.json under the config dir when list omits path.
        cfg = Path(claude_env(args).get("CLAUDE_CONFIG_DIR") or (Path.home() / ".claude"))
        reg_path = cfg / "plugins" / "installed_plugins.json"
        try:
            reg = json.loads(reg_path.read_text(encoding="utf-8"))
            for entry in reg.get("plugins", {}).get("s2t-claude-receiver@s2t-local", []):
                if isinstance(entry, dict) and entry.get("installPath"):
                    install_path = entry["installPath"]
                    break
        except Exception:
            install_path = None
    if not install_path:
        return 2, "install_path_unavailable"
    ok, reason = secure_installed_copy(Path(install_path))
    if not ok:
        # Abort with rollback so an insecure copy is not left active.
        run_claude(args, ["plugin", "uninstall", "s2t-claude-receiver", "--scope", "user", "--json"])
        return 2, f"insecure_installed_copy:{reason}"
    # Verify hooks template is present in the installed copy.
    installed_receiver = Path(install_path) / "hooks" / "receiver.js"
    if not installed_receiver.is_file():
        run_claude(args, ["plugin", "uninstall", "s2t-claude-receiver", "--scope", "user", "--json"])
        return 2, "installed_copy_missing_receiver_hook"
    installed_text = installed_receiver.read_text(encoding="utf-8")
    if "__S2T_BOOTSTRAP_TOKEN__" in installed_text or "__S2T_HUB_URL__" in installed_text:
        return 2, "installed_copy_placeholders_unrendered"
    return 0, {
        "state_file": str(state_path),
        "marketplace_dir": str(market_dir),
        "install_path": str(install_path),
        "plugin_id": info.get("id"),
        "scope": info.get("scope", "user"),
        "template_version": TEMPLATE_VERSION,
        "protocol": PROTOCOL_VERSION,
        "url": state["url"],
        "refreshed": refreshed,
        "rotated": bool(rotate),
        "restart_required": bool(refreshed),
        "note": "用户作用域安装：对所有项目生效；已安装副本权限已收紧为 0700/0600。",
    }


def cmd_install(args: argparse.Namespace) -> int:
    code, result = install_or_update(args, rotate=False)
    return emit_result(args, code, result, kind="INSTALL")


def cmd_update(args: argparse.Namespace) -> int:
    code, result = install_or_update(args, rotate=False)
    return emit_result(args, code, result, kind="UPDATE")


def cmd_rotate(args: argparse.Namespace) -> int:
    # Stop a verified managed hub before rotating tokens so old credentials stop being served.
    state_path = normalize_state_path(args.state_file)
    if not getattr(args, "plugin_dir", None):
        manual_default = default_plugin_dir() if not args.state_file else state_path.parent / "claude-receiver-plugin"
        if manual_default.is_dir() and marker_owned(manual_default):
            args.plugin_dir = str(manual_default)
    if state_path.exists():
        try:
            old_state = json.loads(state_path.read_text(encoding="utf-8"))
        except Exception:
            old_state = {}
        port = old_state.get("port")
        instance_id = old_state.get("instance_id")
        control = old_state.get("control_token")
        if port and control:
            health = probe_health(port, timeout=0.5)
            if health and health.get("service") == SERVICE and health.get("protocol") == PROTOCOL_VERSION:
                challenge = secrets.token_hex(16)
                h = probe_health(port, timeout=0.5, challenge=challenge)
                if h and h.get("instance_id") == instance_id and h.get("proof") == health_proof(control, challenge):
                    if h.get("managed"):
                        shutdown_verified_hub(port, control, timeout=5.0)
                    else:
                        return emit_result(args, 2, "manual_hub_running: stop the manual hub before rotating credentials", kind="ROTATE")
    code, result = install_or_update(args, rotate=True)
    if code != 0:
        return emit_result(args, code, result, kind="ROTATE")
    assert isinstance(result, dict)
    result["message"] = "凭据已轮换并刷新安装副本；旧的已加载会话需重启 Claude 才能使用新凭据。"
    return emit_result(args, 0, result, kind="ROTATE")


def cmd_uninstall(args: argparse.Namespace) -> int:
    state_path = normalize_state_path(args.state_file)
    market_dir = Path(args.marketplace_dir).expanduser() if getattr(args, "marketplace_dir", None) else default_marketplace_dir(state_path)
    info, err, _ = installed_plugin_info(args)
    removed_plugin = False
    if info is not None:
        code, parsed, detail = run_claude(
            args, ["plugin", "uninstall", "s2t-claude-receiver", "--scope", "user", "--json"]
        )
        if code != 0 and "not installed" not in (detail or "").lower():
            return emit_result(args, 2, f"plugin_uninstall_failed:{detail}", kind="UNINSTALL")
        removed_plugin = True
    listed, _, _ = marketplace_listed(args)
    removed_market = False
    if listed:
        code, parsed, detail = run_claude(args, ["plugin", "marketplace", "remove", "s2t-local", "--json"])
        if code != 0 and "not found" not in (detail or "").lower():
            return emit_result(args, 2, f"marketplace_remove_failed:{detail}", kind="UNINSTALL")
        removed_market = True
    if market_dir.exists():
        marker = market_dir / ".s2t-install.json"
        if marker.is_file():
            try:
                data = json.loads(marker.read_text(encoding="utf-8"))
                if data.get("owned_by") == "s2t-claude-receiver":
                    shutil.rmtree(market_dir)
            except Exception:
                pass
    state_removed = False
    if getattr(args, "purge_state", False):
        for path in (state_path, runtime_path(state_path), *lock_paths(state_path)):
            try:
                if path.exists() and marker_owned_state(path):
                    path.unlink()
            except OSError:
                pass
        state_removed = not state_path.exists()
    return emit_result(args, 0, {
        "removed_plugin": removed_plugin,
        "removed_marketplace": removed_market,
        "marketplace_dir_removed": not market_dir.exists(),
        "state_removed": state_removed,
        "state_file": str(state_path),
        "note": "已移除用户作用域插件与本地 marketplace；其他插件、设置与状态文件保持不变。" if not state_removed else "已移除插件、marketplace 与状态文件。",
    }, kind="UNINSTALL")


def marker_owned_state(path: Path) -> bool:
    return path.name.startswith(("claude-receiver.json",))


def emit_result(args: argparse.Namespace, code: int, result, kind: str) -> int:
    if code != 0:
        print(f"FAIL {result}", file=sys.stderr)
        if getattr(args, "json", False):
            print(json.dumps({"ok": False, "kind": kind, "error": str(result)}, ensure_ascii=False))
        return code
    if getattr(args, "json", False):
        print(json.dumps({"ok": True, "kind": kind, "data": result}, ensure_ascii=False))
    else:
        if isinstance(result, dict):
            for key, value in result.items():
                print(f"{key.upper()} {value if not isinstance(value, (dict, list)) else json.dumps(value, ensure_ascii=False)}")
        else:
            print(result)
    return 0


# ---------- health / manager-ish CLI helpers ----------
def probe_health(port: int, timeout: float = 0.5, challenge: str | None = None) -> dict | None:
    import http.client
    path = "/health"
    if challenge:
        path += "?challenge=" + challenge
    conn = http.client.HTTPConnection("127.0.0.1", int(port), timeout=timeout)
    try:
        conn.request("GET", path)
        resp = conn.getresponse()
        raw = resp.read()
        if resp.status != 200 or not raw:
            return None
        data = json.loads(raw.decode("utf-8"))
        return data if isinstance(data, dict) else None
    except Exception:
        return None
    finally:
        try:
            conn.close()
        except Exception:
            pass


def post_signed_json(port: int, path: str, payload: dict, control_token: str,
                     timeout: float = 2.0) -> tuple[int, dict | None]:
    import http.client
    raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    nonce = secrets.token_hex(16)
    ts = str(int(time.time() * 1000))
    mac = auth_mac(control_token, "POST", path, "control", nonce, ts, raw)
    headers = {
        "Content-Type": "application/json",
        "Connection": "close",
        "X-S2T-Protocol": str(PROTOCOL_VERSION),
        "X-S2T-Role": "control",
        "X-S2T-Nonce": nonce,
        "X-S2T-Ts": ts,
        "X-S2T-Mac": mac,
    }
    conn = http.client.HTTPConnection("127.0.0.1", int(port), timeout=timeout)
    try:
        conn.request("POST", path, body=raw, headers=headers)
        resp = conn.getresponse()
        data = resp.read()
        parsed = json.loads(data.decode("utf-8")) if data else None
        return resp.status, parsed
    except Exception:
        return 0, None
    finally:
        try:
            conn.close()
        except Exception:
            pass


def shutdown_verified_hub(port: int, control_token: str, timeout: float = 5.0) -> bool:
    status, data = post_signed_json(port, "/control/shutdown", {"drain_ms": 1500}, control_token, timeout=2.0)
    if status != 200 or not (data or {}).get("ok"):
        return False
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        h = probe_health(port, timeout=0.25)
        if not h:
            return True
        time.sleep(0.05)
    return False


# ---------- Hub ----------
class SessionCondition:
    """Per-session condition using the hub's shared lock."""

    def __init__(self, lock: threading.RLock):
        self.cond = threading.Condition(lock)

    def notify_all(self) -> None:
        self.cond.notify_all()

    def wait(self, timeout: float) -> bool:
        return self.cond.wait(timeout)


class Hub:
    def __init__(self, configuration: dict, test_faults: bool = False, *,
                 managed: bool = False, legacy_compat: bool = False,
                 state_path: Path | None = None):
        self.port = int(configuration["port"])
        self.test_faults = bool(test_faults)
        self.fault_drop_results = 0
        self.managed = bool(managed)
        self.legacy_compat = bool(legacy_compat)
        self.state_path = state_path
        self.instance_id = str(configuration.get("instance_id") or "")
        self.bootstrap_token = str(configuration["bootstrap_token"])
        self.control_token = str(configuration["control_token"])
        self.claude_sessions_dir = Path(
            configuration.get("claude_sessions_dir")
            or os.environ.get("S2T_CLAUDE_SESSIONS_DIR")
            or os.path.expanduser("~/.claude/sessions")
        )
        self.server_wait_max_ms = int(configuration.get("server_wait_max_ms") or DEFAULT_SERVER_WAIT_MAX_MS)
        self.session_expiry_ms = int(configuration.get("session_expiry_ms") or DEFAULT_SESSION_EXPIRY_MS)
        self.credential_ttl_ms = int(configuration.get("credential_ttl_ms") or DEFAULT_CREDENTIAL_TTL_MS)
        self.auth_skew_ms = int(configuration.get("auth_skew_ms") or DEFAULT_AUTH_SKEW_MS)
        self.cleanup_interval_s = float(configuration.get("cleanup_interval_ms") or 0) / 1000.0
        if self.cleanup_interval_s <= 0:
            self.cleanup_interval_s = DEFAULT_CLEANUP_INTERVAL_S
        self.lock = threading.RLock()
        self.sessions_by_key: dict[str, dict] = {}
        self.sessions_by_pid: dict[int, dict] = {}
        self.legacy_tokens: dict[str, str] = {}
        self.seen_nonces: dict[str, float] = {}
        self.next_generation = 0
        self.draining = False
        self.server: ThreadingHTTPServer | None = None
        self._janitor_stop = threading.Event()
        self._janitor_thread: threading.Thread | None = None

    def attach_server(self, server: ThreadingHTTPServer) -> None:
        self.server = server

    # ---------- identity ----------
    def registry_for_pid(self, pid: int) -> dict | None:
        path = self.claude_sessions_dir / f"{pid}.json"
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except Exception:
            return None
        if not isinstance(data, dict):
            return None
        if data.get("pid") != pid or data.get("kind") != "interactive":
            return None
        session_id = data.get("sessionId")
        if not isinstance(session_id, str) or not session_id:
            return None
        return data

    def identify_client_session(self, client_port: int) -> dict | None:
        uid = os.getuid()
        candidates = lsof_client_pids(client_port)
        for pid in candidates:
            if pid_uid(pid) != uid:
                continue
            seen = set()
            probe = pid
            while probe and probe > 1 and probe not in seen and len(seen) < 6:
                seen.add(probe)
                registry = self.registry_for_pid(probe)
                if registry is not None and pid_alive(probe) and pid_uid(probe) == uid:
                    env = ps_env_identity(probe)
                    pid_start = process_start_id(probe)
                    if not pid_start:
                        return None
                    return {
                        "pid": probe,
                        "pid_start": pid_start,
                        "session_id": registry.get("sessionId"),
                        "surface_id": cmux_surface_id(env),
                        "workspace_id": env.get("CMUX_WORKSPACE_ID") or "",
                        "name": registry.get("name"),
                        "cwd": registry.get("cwd"),
                        "claude_version": registry.get("version"),
                    }
                probe = parent_pid(probe)
        return None

    def _env_matches_identity(self, record: dict) -> bool:
        env = ps_env_identity(record["pid"])
        if cmux_surface_id(env) != record.get("surface_id"):
            return False
        if record.get("workspace_id") and env.get("CMUX_WORKSPACE_ID") != record.get("workspace_id"):
            return False
        return True

    def session_live(self, record: dict, now: float | None = None, *, full: bool = False) -> bool:
        now = now or time.time()
        if record.get("closed"):
            return False
        pid = record.get("pid")
        if not isinstance(pid, int) or not pid_alive(pid):
            return False
        registry = self.registry_for_pid(pid)
        if registry is None or registry.get("sessionId") != record.get("session_id"):
            return False
        if now - float(record.get("last_poll", 0.0)) > self.session_expiry_ms / 1000.0:
            return False
        pid_start = record.get("pid_start")
        if pid_start and process_start_id(pid) != pid_start:
            return False
        location = record.get("location")
        if isinstance(location, dict) and location.get("type") == "tmux":
            if not full:
                return True
            ok, _reason, verified, _check = verify_tmux_location(pid, location)
            if not ok or verified != location:
                return False
            return True
        if full:
            if pid_uid(pid) != os.getuid():
                return False
            if not self._env_matches_identity(record):
                return False
        return True

    def remove_session_record(self, record: dict, *, reason: str = "session_closed") -> None:
        if record.get("closed"):
            return
        record["closed"] = True
        for key in record.get("key_aliases", []):
            if self.sessions_by_key.get(key) is record:
                self.sessions_by_key.pop(key, None)
        legacy = record.get("legacy_token")
        if legacy and self.legacy_tokens.get(legacy) == record.get("key_id"):
            self.legacy_tokens.pop(legacy, None)
        if self.sessions_by_pid.get(record.get("pid")) is record:
            self.sessions_by_pid.pop(record.get("pid"), None)
        pending = record.get("pending")
        if pending and not pending["event"].is_set():
            if pending.get("delivered"):
                pending["response"] = canonical_response(
                    pending, ok=False, status="unknown", definite=False,
                    code="receipt_lost",
                )
            else:
                pending["response"] = canonical_response(
                    pending, ok=False, status="failed", definite=True,
                    code=reason,
                    message="目标会话已关闭，未确认写入",
                )
            pending["event"].set()
        cond = record.get("cond")
        if cond is not None:
            cond.notify_all()

    # ---------- signed auth ----------
    def _remember_nonce(self, role: str, nonce: str, now: float) -> bool:
        key = role + ":" + nonce
        with self.lock:
            # Opportunistic prune.
            if len(self.seen_nonces) > 4096:
                cutoff = now - self.auth_skew_ms / 1000.0 * 2
                for k, exp in list(self.seen_nonces.items()):
                    if exp < cutoff:
                        self.seen_nonces.pop(k, None)
            existing = self.seen_nonces.get(key)
            if existing is not None and existing >= now:
                return False
            self.seen_nonces[key] = now + self.auth_skew_ms / 1000.0 * 2
            return True

    def verify_signed(self, headers, method: str, path: str, raw: bytes,
                      expected_role: str) -> tuple[bool, dict | None, str | None]:
        if (headers.get("X-S2T-Protocol") or "") != str(PROTOCOL_VERSION):
            return False, None, "auth_required"
        role = (headers.get("X-S2T-Role") or "").strip()
        if role != expected_role:
            return False, None, "invalid_role"
        nonce = (headers.get("X-S2T-Nonce") or "").strip()
        ts = (headers.get("X-S2T-Ts") or "").strip()
        mac = (headers.get("X-S2T-Mac") or "").strip().lower()
        if not NONCE_RE.match(nonce) or not ts.isdigit() or not HEX_RE.match(mac):
            return False, None, "invalid_auth"
        ts_ms = int(ts)
        now_ms = int(time.time() * 1000)
        if abs(now_ms - ts_ms) > self.auth_skew_ms:
            return False, None, "auth_expired"
        key_id = None
        record = None
        if role == "control":
            secret = self.control_token
            if not hmac.compare_digest(mac, auth_mac(secret, method, path, role, nonce, ts, raw)):
                return False, None, "control_auth_failed"
        elif role == "bootstrap":
            secret = self.bootstrap_token
            if not hmac.compare_digest(mac, auth_mac(secret, method, path, role, nonce, ts, raw)):
                return False, None, "bootstrap_auth_failed"
        elif role == "session":
            key_id = (headers.get("X-S2T-Key") or "").strip()
            if not key_id:
                return False, None, "unknown_session"
            with self.lock:
                record = self.sessions_by_key.get(key_id)
                if record is None:
                    return False, None, "unknown_session"
                if record.get("closed"):
                    return False, None, "session_closed"
                if now_ms > int(record.get("credential_expires_at", 0)):
                    return False, None, "session_expired"
                secret = record.get("secret", "")
            if not hmac.compare_digest(mac, auth_mac(secret, method, path, role, nonce, ts, raw)):
                if role == "session":
                    return False, None, "session_auth_failed"
                return False, None, "invalid_auth"
        else:
            return False, None, "invalid_role"
        if not self._remember_nonce(role, nonce, time.time()):
            return False, None, "replay_detected"
        return True, {"role": role, "key_id": key_id, "record": record}, None

    # ---------- lifecycle ----------
    @staticmethod
    def registration_capabilities(handshake: dict | None, legacy: bool) -> tuple[list[str], str | None, str, str]:
        # Protocol version and runtime-declared capabilities gate compatibility.
        # Template/extension version strings are diagnostic metadata only.
        if legacy:
            return ["fill", "submit"], None, "", ""
        data = handshake if isinstance(handshake, dict) else {}
        protocol = str(data.get("protocol_version") or "").strip()
        template = str(data.get("template_version") or "").strip()
        if protocol != str(PROTOCOL_VERSION):
            return [], "protocol_version_unverified", protocol, template
        declared = data.get("capabilities")
        declared = declared if isinstance(declared, dict) else {}
        actions = [action for action in ("fill", "submit") if declared.get(action) is True]
        if not actions:
            return [], "no_verified_declared_action", protocol, template
        return actions, None, protocol, template

    def register(self, bootstrap_token: str, client_port: int, *,
                 legacy: bool = False, handshake: dict | None = None) -> tuple[int, dict]:
        if not hmac.compare_digest(bootstrap_token or "", self.bootstrap_token):
            return 401, {
                "ok": False,
                "error": "invalid_bootstrap_token" if legacy else "bootstrap_auth_failed",
            }
        identity = self.identify_client_session(client_port)
        if not identity:
            return 403, {"ok": False, "error": "identity_unavailable"}
        handshake_data = handshake if isinstance(handshake, dict) else {}
        reported_location = handshake_data.get("location")
        tmux_check = None
        if isinstance(reported_location, dict) and reported_location.get("type") == "tmux":
            ok_loc, loc_reason, verified_location, tmux_check = verify_tmux_location(
                identity["pid"], reported_location
            )
            if not ok_loc:
                return 403, {"ok": False, "error": loc_reason or "location_invalid"}
            location = verified_location
            surface_id = ""
            workspace_id = ""
        else:
            surface_id = identity.get("surface_id") or ""
            workspace_id = identity.get("workspace_id") or ""
            if not surface_id:
                return 403, {"ok": False, "error": "not_in_cmux"}
            location = {"type": "cmux", "surface_id": surface_id, "workspace_id": workspace_id}
            if isinstance(reported_location, dict) and reported_location.get("type") == "cmux":
                if reported_location.get("surface_id") and reported_location.get("surface_id") != surface_id:
                    return 403, {"ok": False, "error": "identity_mismatch"}
                if reported_location.get("workspace_id") and reported_location.get("workspace_id") != workspace_id:
                    return 403, {"ok": False, "error": "identity_mismatch"}
        actions, capability_reason, client_protocol, extension_version = self.registration_capabilities(
            handshake, legacy
        )
        now = time.time()
        now_ms = int(now * 1000)
        location_key = json.dumps(location, sort_keys=True, separators=(",", ":"))
        with self.lock:
            existing = self.sessions_by_pid.get(identity["pid"])
            same_identity = (
                existing is not None
                and not existing.get("closed")
                and existing.get("session_id") == identity.get("session_id")
                and existing.get("location_key", "") == location_key
                and self.session_live(existing, now, full=True)
            )
            if existing is not None and not same_identity:
                # Same PID restarted/replaced: old in-flight request becomes unknown.
                self.remove_session_record(existing)
            if same_identity:
                record = existing
                key_id = secrets.token_hex(12)
                secret = secrets.token_hex(24)
                record.setdefault("key_aliases", []).append(key_id)
                record["key_id"] = key_id
                record["secret"] = secret
                record["credential_expires_at"] = now_ms + self.credential_ttl_ms
                record["last_poll"] = now
                record["credential_expires_at_ms"] = record["credential_expires_at"]
                record["name"] = identity.get("name")
                record["cwd"] = identity.get("cwd")
                record["claude_version"] = identity.get("claude_version")
                record["actions"] = actions
                record["capability_reason"] = capability_reason
                record["protocol_version"] = client_protocol
                record["extension_version"] = extension_version
                record["location"] = location
                record["location_key"] = location_key
                record["tmux_check"] = tmux_check
                self.sessions_by_key[key_id] = record
                legacy_token = None
                if legacy:
                    old_legacy = record.get("legacy_token")
                    if old_legacy:
                        self.legacy_tokens.pop(old_legacy, None)
                    legacy_token = secrets.token_hex(24)
                    record["legacy_token"] = legacy_token
                    self.legacy_tokens[legacy_token] = key_id
            else:
                key_id = secrets.token_hex(12)
                secret = secrets.token_hex(24)
                legacy_token = secrets.token_hex(24) if legacy else None
                self.next_generation += 1
                record = {
                    **identity,
                    "agent": "claude",
                    "surface_id": surface_id,
                    "workspace_id": workspace_id,
                    "location": location,
                    "location_key": location_key,
                    "tmux_check": tmux_check,
                    "generation": self.next_generation,
                    "key_id": key_id,
                    "key_aliases": [key_id],
                    "secret": secret,
                    "legacy_token": legacy_token,
                    "actions": actions,
                    "capability_reason": capability_reason,
                    "protocol_version": client_protocol,
                    "extension_version": extension_version,
                    "registered_at": now,
                    "updated_at": now,
                    "last_poll": now,
                    "credential_expires_at": now_ms + self.credential_ttl_ms,
                    "pending": None,
                    "waiting": False,
                    "closed": False,
                }
                record["cond"] = SessionCondition(self.lock)
                self.sessions_by_key[key_id] = record
                self.sessions_by_pid[identity["pid"]] = record
                if legacy_token:
                    self.legacy_tokens[legacy_token] = key_id
        reply = {
            "ok": True,
            "protocol": PROTOCOL_VERSION,
            "key_id": key_id,
            "session_secret": secret,
            "credential_expires_at_ms": now_ms + self.credential_ttl_ms,
            "server_wait_max_ms": self.server_wait_max_ms,
            "session_expires_ms": self.session_expiry_ms,
            "agent": "claude",
            "generation": record.get("generation"),
            "location": location,
            "actions": actions,
            "capability_reason": capability_reason,
        }
        if legacy:
            reply["token"] = legacy_token
        return 200, reply

    def resolve_session(self, key_id: str) -> tuple[dict | None, int, dict | None]:
        with self.lock:
            record = self.sessions_by_key.get(key_id)
            if record is None:
                return None, 401, {"ok": False, "error": "unknown_session"}
            if record.get("closed"):
                return None, 401, {"ok": False, "error": "session_closed"}
            return record, 200, None

    def resolve_legacy_token(self, token: str) -> tuple[str | None, int, dict | None]:
        token = token or ""
        with self.lock:
            key_id = self.legacy_tokens.get(token)
            if key_id is None:
                return None, 401, {"ok": False, "error": "unknown_session"}
            record = self.sessions_by_key.get(key_id)
            if record is None or record.get("closed"):
                return None, 401, {"ok": False, "error": "session_closed"}
            return key_id, 200, None

    def _deliver_pending_locked(self, record: dict, pending: dict) -> dict:
        pending["delivered"] = True
        pending["delivered_at"] = time.time()
        item = {
            "request_id": pending["request_id"],
            "target_version": pending["target_version"],
            "action": pending["action"],
            "text": pending.get("text", ""),
        }
        # Text only needs to cross once to the session plugin; do not retain it.
        pending["text"] = None
        return item

    def poll(self, key_id: str, wait_ms: int = 0, *, legacy: bool = False,
             is_connected=None) -> tuple[int, dict]:
        now = time.time()
        with self.lock:
            record = self.sessions_by_key.get(key_id)
            if record is None:
                return 401, {"ok": False, "error": "unknown_session"}
            if record.get("closed"):
                return 401, {"ok": False, "error": "session_closed"}
            if not legacy:
                if int(now * 1000) > int(record.get("credential_expires_at", 0)):
                    return 401, {"ok": False, "error": "session_expired"}
            if not self.session_live(record, now):
                self.remove_session_record(record)
                return 401, {"ok": False, "error": "session_closed"}
            if record.get("waiting"):
                return 409, {"ok": False, "error": "poll_in_progress"}
            try:
                wait_ms = int(wait_ms or 0)
            except Exception:
                wait_ms = 0
            if legacy or wait_ms <= 0 or self.server_wait_max_ms <= 0:
                wait_ms = 0
            else:
                wait_ms = min(wait_ms, self.server_wait_max_ms)
            record["last_poll"] = now
            record["updated_at"] = now
            pending = record.get("pending")
            if pending is not None and not pending.get("delivered"):
                if not self.session_live(record, now, full=True):
                    self.remove_session_record(record, reason="identity_invalid")
                    return 401, {"ok": False, "error": "session_closed"}
                item = self._deliver_pending_locked(record, pending)
                return 200, {"ok": True, "next": item}
            if pending is not None and pending.get("delivered"):
                # Only one delivery per request; still return immediately.
                return 200, {"ok": True, "next": None}
            if wait_ms <= 0:
                return 200, {"ok": True, "next": None}
            record["waiting"] = True
            cond: SessionCondition = record["cond"]
            deadline = time.monotonic() + wait_ms / 1000.0
            last_check = time.monotonic()
            disconnected = False
            try:
                while True:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        break
                    # Wait on the shared condition; releases hub.lock while sleeping.
                    cond.wait(min(remaining, 0.25))
                    if record.get("closed") or self.sessions_by_key.get(key_id) is not record:
                        return 401, {"ok": False, "error": "session_closed"}
                    now = time.time()
                    if time.monotonic() - last_check >= 0.5:
                        last_check = time.monotonic()
                        if not self.session_live(record, now):
                            self.remove_session_record(record)
                            return 401, {"ok": False, "error": "session_closed"}
                        if is_connected is not None and not is_connected():
                            disconnected = True
                            break
                    pending = record.get("pending")
                    if pending is not None and not pending.get("delivered"):
                        # Re-verify identity before handing text to the session.
                        if not self.session_live(record, now, full=True):
                            self.remove_session_record(record, reason="identity_invalid")
                            return 401, {"ok": False, "error": "session_closed"}
                        item = self._deliver_pending_locked(record, pending)
                        return 200, {"ok": True, "next": item}
                    if record.get("draining"):
                        break
                if not disconnected:
                    record["last_poll"] = time.time()
                    record["updated_at"] = record["last_poll"]
                return 200, {"ok": True, "next": None}
            finally:
                record["waiting"] = False
                if not record.get("closed"):
                    cond.notify_all()

    def result(self, key_id: str, body: dict, *, legacy: bool = False) -> tuple[int, dict]:
        with self.lock:
            record = self.sessions_by_key.get(key_id)
            if record is None:
                return 401, {"ok": False, "error": "unknown_session"}
            if record.get("closed"):
                return 401, {"ok": False, "error": "session_closed"}
            pending = record.get("pending")
            if pending is None:
                return 200, {"ok": False, "error": "no_pending_request"}
            if not pending.get("delivered"):
                return 200, {"ok": False, "error": "request_not_delivered"}
            if pending["event"].is_set() or pending.get("response") is not None:
                # Duplicate/late result for a request already settled: discard.
                return 200, {"ok": True, "ignored": True, "reason": "duplicate_result"}
            if (body.get("request_id") != pending["request_id"]
                    or str(body.get("target_version")) != str(pending["target_version"])
                    or body.get("action") != pending["action"]):
                return 400, {"ok": False, "error": "request_mismatch"}
            if self.test_faults and self.fault_drop_results > 0:
                self.fault_drop_results -= 1
                return 200, {"ok": True}
            ok = bool(body.get("ok"))
            status = body.get("status")
            definite = body.get("definite")
            if definite is None:
                definite = status != "unknown"
            pending["response"] = canonical_response(
                pending, ok=ok, status=status, definite=bool(definite),
                code=body.get("code"), message=body.get("message"),
            )
            pending["event"].set()
            record["updated_at"] = time.time()
            return 200, {"ok": True}

    def find_live_session(self, target: dict, now: float) -> tuple[dict | None, str | None]:
        session_id = target.get("session_id")
        if not isinstance(session_id, str) or not session_id:
            return None, "invalid_target"
        requests_surface = target.get("surface_id")
        requests_workspace = target.get("workspace_id")
        requests_agent = target.get("agent") or ""
        requests_generation = target.get("generation")
        if requests_generation is not None:
            requests_generation = str(requests_generation)
        requests_location = target.get("location")
        tmux_target = isinstance(requests_location, dict) and requests_location.get("type") == "tmux"
        if tmux_target:
            if (not requests_location.get("pane_id")
                    or not isinstance(requests_location.get("socket"), str)
                    or not isinstance(requests_location.get("server_pid"), int)
                    or not isinstance(requests_location.get("server_start"), str)):
                return None, "invalid_target"
        matched_by_surface = None
        mismatch = False
        seen = set()
        for record in list(self.sessions_by_key.values()):
            if record.get("closed") or id(record) in seen:
                continue
            seen.add(id(record))
            loc = record.get("location") or {}
            loc_is_tmux = isinstance(loc, dict) and loc.get("type") == "tmux"
            if not self.session_live(record, now, full=loc_is_tmux):
                continue
            if record.get("session_id") != session_id:
                continue
            agent = record.get("agent") or "claude"
            if requests_agent and requests_agent != agent:
                mismatch = True
                continue
            if agent != "claude" and (requests_generation is None or requests_generation == ""):
                mismatch = True
                continue
            if requests_generation not in (None, "") and str(record.get("generation")) != requests_generation:
                mismatch = True
                continue
            if tmux_target:
                if not loc_is_tmux:
                    mismatch = True
                    continue
                fields_match = True
                for key in ("pane_id", "socket", "server_pid", "server_start"):
                    if requests_location.get(key) != loc.get(key):
                        fields_match = False
                        break
                if fields_match:
                    for key in ("tmux_session_id", "window_id"):
                        if requests_location.get(key) and requests_location.get(key) != loc.get(key):
                            fields_match = False
                            break
                if not fields_match:
                    mismatch = True
                    continue
                return record, None
            if loc_is_tmux:
                mismatch = True
                continue
            if requests_surface and record.get("surface_id") != requests_surface:
                matched_by_surface = record
                continue
            if requests_workspace and record.get("workspace_id") and (
                    str(record.get("workspace_id")).lower() != str(requests_workspace).lower()):
                continue
            return record, None
        if matched_by_surface is not None or mismatch:
            return None, "target_mismatch"
        return None, "target_unavailable"

    def control_request(self, body: dict, *, is_connected=None) -> tuple[int, dict]:
        request_id = body.get("request_id")
        target = body.get("target")
        target_version = body.get("target_version")
        action = body.get("action")
        text = body.get("text")
        if (not isinstance(request_id, str) or not request_id
                or not isinstance(target, dict)
                or target_version is None
                or action not in ("fill", "submit")
                or not isinstance(text, str) or not text.strip()):
            return 400, {
                "ok": False, "status": "failed", "definite": True,
                "code": "invalid_request", "request_id": request_id,
                "target_version": target_version, "action": action,
                "message": "接收端收到无效的请求参数",
            }
        timeout_ms = body.get("timeout_ms", 4000)
        try:
            timeout_ms = int(timeout_ms)
        except Exception:
            timeout_ms = 4000
        timeout_ms = max(100, min(timeout_ms, 60000))
        now = time.time()
        with self.lock:
            if self.draining:
                return 200, {
                    "ok": False, "status": "failed", "definite": True,
                    "code": "hub_draining", "request_id": request_id,
                    "target_version": target_version, "action": action,
                    "message": "本地接收端正在切换或停止，未发送；请稍后重新确认",
                }
            record, reason = self.find_live_session(target, now)
            if record is None:
                return 200, {
                    "ok": False,
                    "status": "failed",
                    "definite": True,
                    "code": reason or "target_unavailable",
                    "request_id": request_id,
                    "target_version": target_version,
                    "action": action,
                    "message": "目标会话不可用或身份不匹配，已停止写入",
                }
            if action not in (record.get("actions") or []):
                return 200, {
                    "ok": False,
                    "status": "failed",
                    "definite": True,
                    "code": "unsupported_action",
                    "request_id": request_id,
                    "target_version": target_version,
                    "action": action,
                    "message": CODE_MESSAGES["unsupported_action"],
                }
            if record.get("pending") is not None:
                return 200, {
                    "ok": False,
                    "status": "failed",
                    "definite": False,
                    "code": "in_flight",
                    "request_id": request_id,
                    "target_version": target_version,
                    "action": action,
                    "message": "该目标已有发送中的请求",
                }
            pending = {
                "request_id": request_id,
                "target_version": target_version,
                "action": action,
                "text": text,
                "delivered": False,
                "created_at": now,
                "event": threading.Event(),
                "response": None,
            }
            record["pending"] = pending
            cond = record.get("cond")
            if cond is not None:
                cond.notify_all()

        deadline = time.monotonic() + timeout_ms / 1000.0
        while not pending["event"].is_set():
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            if is_connected is not None and not pending.get("delivered") and not is_connected():
                break
            pending["event"].wait(min(0.1, remaining))
        with self.lock:
            if not pending["event"].is_set():
                if pending.get("delivered"):
                    response = canonical_response(
                        pending, ok=False, status="unknown", definite=False,
                        code="receipt_lost",
                    )
                else:
                    response = canonical_response(
                        pending, ok=False, status="failed", definite=True,
                        code="target_timeout",
                        message="等待目标会话接收超时，未确认写入",
                    )
            else:
                response = pending["response"]
            if record.get("pending") is pending:
                record["pending"] = None
            if isinstance(pending.get("text"), str):
                pending["text"] = None
        return 200, response

    def status(self) -> dict:
        now = time.time()
        with self.lock:
            sessions = []
            seen_ids = set()
            for record in self.sessions_by_key.values():
                if record.get("closed") or id(record) in seen_ids:
                    continue
                seen_ids.add(id(record))
                pending = record.get("pending")
                sessions.append({
                    "pid": record.get("pid"),
                    "session_id": record.get("session_id"),
                    "surface_id": record.get("surface_id") or "",
                    "workspace_id": record.get("workspace_id") or "",
                    "location": record.get("location"),
                    "generation": record.get("generation"),
                    "name": record.get("name"),
                    "cwd": record.get("cwd"),
                    "agent": record.get("agent") or "claude",
                    "actions": list(record.get("actions") or []),
                    "capability_reason": record.get("capability_reason"),
                    "protocol_version": record.get("protocol_version", ""),
                    "extension_version": record.get("extension_version", ""),
                    "live": self.session_live(record, now),
                    "registered_at": record.get("registered_at"),
                    "updated_at": record.get("updated_at"),
                    "last_poll_age_ms": int(max(0.0, now - record.get("last_poll", now)) * 1000),
                    "waiting": bool(record.get("waiting")),
                    "pending_request_id": pending.get("request_id") if pending else None,
                    "pending_action": pending.get("action") if pending else None,
                    "pending_delivered": bool(pending.get("delivered")) if pending else False,
                })
            return {
                "ok": True,
                "service": SERVICE,
                "protocol": PROTOCOL_VERSION,
                "version": HUB_VERSION,
                "backend": "python",
                "instance_id": self.instance_id,
                "managed": self.managed,
                "draining": self.draining,
                "capabilities": list(HUB_CAPABILITIES),
                "pid": os.getpid(),
                "port": self.port,
                "template_version": TEMPLATE_VERSION,
                "server_wait_max_ms": self.server_wait_max_ms,
                "session_expiry_ms": self.session_expiry_ms,
                "sessions": sessions,
            }

    # ---------- cleanup / drain ----------
    def cleanup_sessions(self) -> int:
        removed = 0
        with self.lock:
            now = time.time()
            for record in list(self.sessions_by_key.values()):
                if record.get("closed"):
                    continue
                if not self.session_live(record, now):
                    self.remove_session_record(record)
                    removed += 1
        return removed

    def start_janitor(self) -> None:
        if self._janitor_thread is not None:
            return

        def loop():
            while not self._janitor_stop.wait(self.cleanup_interval_s):
                try:
                    self.cleanup_sessions()
                except Exception:
                    pass

        self._janitor_thread = threading.Thread(target=loop, daemon=True)
        self._janitor_thread.start()

    def stop_janitor(self) -> None:
        self._janitor_stop.set()

    def begin_drain(self, drain_ms: int = 1500, *, delay_s: float = 0.05) -> None:
        with self.lock:
            self.draining = True

        def worker():
            if delay_s > 0:
                time.sleep(delay_s)
            deadline = time.monotonic() + max(0, drain_ms) / 1000.0
            while time.monotonic() < deadline:
                with self.lock:
                    active = any(
                        rec.get("pending") is not None
                        for rec in self.sessions_by_key.values()
                        if not rec.get("closed")
                    )
                    for rec in self.sessions_by_key.values():
                        cond = rec.get("cond")
                        if cond is not None:
                            cond.notify_all()
                if not active:
                    break
                time.sleep(0.05)
            with self.lock:
                for rec in self.sessions_by_key.values():
                    if rec.get("closed"):
                        continue
                    rec["draining"] = True
                    pending = rec.get("pending")
                    if pending is not None and not pending["event"].is_set():
                        if pending.get("delivered"):
                            pending["response"] = canonical_response(
                                pending, ok=False, status="unknown", definite=False,
                                code="receipt_lost",
                            )
                        else:
                            pending["response"] = canonical_response(
                                pending, ok=False, status="failed", definite=True,
                                code="hub_draining",
                                message="本地接收端已停止，未发送",
                            )
                        pending["event"].set()
                    cond = rec.get("cond")
                    if cond is not None:
                        cond.notify_all()
            server = self.server
            if server is not None:
                try:
                    server.shutdown()
                except Exception:
                    pass
            else:
                # No server attached (unit usage): terminate process after drain.
                os._exit(0)

        threading.Thread(target=worker, daemon=True).start()


CODE_MESSAGES = {
    "busy": "目标忙碌、对话进行中或等待授权，已拒绝写入",
    "draft_present": "目标输入框已有草稿，已拒绝覆盖",
    "composer_unavailable": "目标输入框当前不可用（对话框占用或未就绪）",
    "fill_failed": "填入失败，未确认写入",
    "fill_unverified": "填入后校验不一致，结果未知；请先核对接收端",
    "submit_error": "提交结果未知，请先核对接收端；禁止自动重试",
    "submit_unverified": "提交结果未知，请先核对接收端；禁止自动重试",
    "submit_dropped": "提交被接收端拒绝，未发送",
    "unsupported_action": "接收端不支持该动作",
    "receipt_lost": "等待接收回执超时，结果未知；请先核对接收端，禁止自动重试",
    "target_timeout": "等待目标会话接收超时，未确认写入",
    "in_flight": "该目标已有发送中的请求，已屏蔽重复确认",
    "hub_draining": "本地接收端正在切换或停止，未发送",
    "identity_invalid": "目标会话身份校验失败，已停止写入",
}


def canonical_response(pending: dict, *, ok: bool, status: str | None,
                       definite: bool, code: str | None = None,
                       message: str | None = None) -> dict:
    action = pending.get("action")
    if status is None:
        status = ("filled" if action == "fill" else "submitted") if ok else (
            "unknown" if not definite else "failed"
        )
    if ok:
        status = status if status in ("filled", "submitted") else (
            "filled" if action == "fill" else "submitted"
        )
        definite = True
        code = None
    elif not definite and status != "unknown":
        status = "unknown"
    elif definite and status == "unknown":
        status = "failed"
    if not ok:
        if not code:
            code = "receipt_lost" if not definite else "rejected"
        if not message:
            message = CODE_MESSAGES.get(code, "目标拒绝写入")
    return {
        "ok": ok,
        "status": status,
        "definite": definite,
        "code": code,
        "message": message,
        "request_id": pending.get("request_id"),
        "target_version": pending.get("target_version"),
        "action": action,
    }


def make_handler(hub: Hub):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):  # no request paths/tokens/text in logs
            return

        def handle_expect_100(self):
            # Same-connection server proof: control clients send Expect: 100-continue plus a
            # random challenge and withhold the request body (which may carry prompt text)
            # until the server proves possession of the control secret on this connection.
            challenge = (self.headers.get("X-S2T-Challenge") or "").strip()
            self.send_response_only(100)
            self.send_header("X-S2T-Protocol", str(PROTOCOL_VERSION))
            if CHALLENGE_RE.match(challenge):
                self.send_header("X-S2T-Challenge", challenge)
                self.send_header("X-S2T-Proof", conn_proof(hub.control_token, challenge))
            self.end_headers()
            try:
                self.wfile.flush()
            except OSError:
                return False
            return True

        def _client_connected(self) -> bool:
            try:
                readable, _, _ = select.select([self.connection], [], [], 0)
                if not readable:
                    return True
                data = self.connection.recv(1, socket.MSG_PEEK)
                return data != b""
            except Exception:
                return False

        def _send_json(self, status: int, obj: dict) -> None:
            body = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            try:
                self.send_response(status)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("X-S2T-Protocol", str(PROTOCOL_VERSION))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError, OSError):
                pass
            self.close_connection = True

        def _read_body(self) -> tuple[bytes | None, dict | None, str | None]:
            try:
                length = int(self.headers.get("Content-Length", "0") or "0")
            except ValueError:
                return None, None, "invalid_length"
            if length < 0 or length > MAX_BODY_BYTES:
                return None, None, "body_too_large"
            raw = self.rfile.read(length) if length else b""
            if not raw:
                return raw, {}, None
            try:
                data = json.loads(raw.decode("utf-8"))
            except Exception:
                return raw, None, "invalid_json"
            if not isinstance(data, dict):
                return raw, None, "invalid_json"
            return raw, data, None

        def do_GET(self):
            parsed = urlparse(self.path)
            if parsed.path == "/health":
                challenge = None
                if parsed.query:
                    params = parse_qs(parsed.query)
                    values = params.get("challenge")
                    if values:
                        candidate = values[0]
                        if not CHALLENGE_RE.match(candidate):
                            self._send_json(400, {"ok": False, "error": "invalid_challenge"})
                            return
                        challenge = candidate
                reply = {
                    "ok": True,
                    "service": SERVICE,
                    "protocol": PROTOCOL_VERSION,
                    "version": HUB_VERSION,
                    "backend": "python",
                    "instance_id": hub.instance_id,
                    "pid": os.getpid(),
                    "port": hub.port,
                    "managed": hub.managed,
                    "draining": hub.draining,
                    "template_version": TEMPLATE_VERSION,
                    "capabilities": list(HUB_CAPABILITIES),
                }
                if challenge is not None:
                    reply["challenge"] = challenge
                    reply["proof"] = health_proof(hub.control_token, challenge)
                self._send_json(200, reply)
            else:
                self._send_json(404, {"ok": False, "error": "not_found"})

        def _require_control(self, path: str, raw: bytes) -> tuple[bool, dict | None, str | None]:
            if (self.headers.get("X-S2T-Protocol") or "") == str(PROTOCOL_VERSION):
                return hub.verify_signed(self.headers, "POST", path, raw, "control")
            if hub.legacy_compat:
                supplied = (self.headers.get("X-S2T-Control-Token") or "").encode()
                if hmac.compare_digest(supplied, hub.control_token.encode()):
                    return True, {"legacy": True, "role": "control"}, None
                return False, None, "control_auth_failed"
            return False, None, "auth_required"

        def do_POST(self):
            parsed = urlparse(self.path)
            path = parsed.path
            raw, body, err = self._read_body()
            if err:
                self._send_json(400, {"ok": False, "error": err})
                return
            assert raw is not None and body is not None
            signed = (self.headers.get("X-S2T-Protocol") or "") == str(PROTOCOL_VERSION)
            if path == "/agents/register":
                # Pi/OMP receiver extensions require the Go hub's multi-agent
                # protocol; the Python hub explicitly refuses rather than
                # pretending they are unsupported surfaces.
                self._send_json(403, {
                    "ok": False,
                    "error": "agent_backend_unsupported",
                    "message": "Python Hub 不支持 Pi/OMP 接收端；请切换到 Go Hub 并重启",
                })
                return
            if path == "/register":
                if signed:
                    ok, info, aerr = hub.verify_signed(self.headers, "POST", path, raw, "bootstrap")
                    if not ok:
                        self._send_json(401, {"ok": False, "error": aerr or "bootstrap_auth_failed"})
                        return
                    status, reply = hub.register(
                        hub.bootstrap_token, self.client_address[1], legacy=False, handshake=body
                    )
                    self._send_json(status, reply)
                    return
                if not hub.legacy_compat:
                    self._send_json(401, {"ok": False, "error": "auth_required"})
                    return
                status, reply = hub.register(
                    str(body.get("bootstrap_token") or ""), self.client_address[1], legacy=True,
                    handshake=None,
                )
                self._send_json(status, reply)
                return
            if path == "/poll":
                if signed:
                    ok, info, aerr = hub.verify_signed(self.headers, "POST", path, raw, "session")
                    if not ok:
                        self._send_json(401, {"ok": False, "error": aerr or "session_auth_failed"})
                        return
                    status, reply = hub.poll(
                        str(info.get("key_id") or ""), body.get("wait_ms", 0), legacy=False,
                        is_connected=self._client_connected,
                    )
                    self._send_json(status, reply)
                    return
                if not hub.legacy_compat:
                    self._send_json(401, {"ok": False, "error": "auth_required"})
                    return
                key_id, status, error_reply = hub.resolve_legacy_token(str(body.get("token") or ""))
                if key_id is None:
                    self._send_json(status, error_reply or {"ok": False, "error": "unknown_session"})
                    return
                status, reply = hub.poll(key_id, 0, legacy=True)
                self._send_json(status, reply)
                return
            if path == "/result":
                if signed:
                    ok, info, aerr = hub.verify_signed(self.headers, "POST", path, raw, "session")
                    if not ok:
                        self._send_json(401, {"ok": False, "error": aerr or "session_auth_failed"})
                        return
                    status, reply = hub.result(str(info.get("key_id") or ""), body, legacy=False)
                    self._send_json(status, reply)
                    return
                if not hub.legacy_compat:
                    self._send_json(401, {"ok": False, "error": "auth_required"})
                    return
                key_id, status, error_reply = hub.resolve_legacy_token(str(body.get("token") or ""))
                if key_id is None:
                    self._send_json(status, error_reply or {"ok": False, "error": "unknown_session"})
                    return
                status, reply = hub.result(key_id, body, legacy=True)
                self._send_json(status, reply)
                return
            if path in ("/request", "/status", "/control/shutdown", "/control/fault"):
                ok, info, aerr = self._require_control(path, raw)
                if not ok:
                    self._send_json(401, {"ok": False, "error": aerr or "control_auth_failed"})
                    return
                if path == "/request":
                    status, reply = hub.control_request(body, is_connected=self._client_connected)
                    self._send_json(status, reply)
                    return
                if path == "/status":
                    self._send_json(200, hub.status())
                    return
                if path == "/control/shutdown":
                    drain_ms = body.get("drain_ms", 1500)
                    try:
                        drain_ms = int(drain_ms)
                    except Exception:
                        drain_ms = 1500
                    drain_ms = max(0, min(drain_ms, 10000))
                    hub.begin_drain(drain_ms)
                    self._send_json(200, {"ok": True, "draining": True, "drain_ms": drain_ms})
                    return
                if path == "/control/fault":
                    if not hub.test_faults:
                        self._send_json(404, {"ok": False, "error": "test_faults_disabled"})
                        return
                    with hub.lock:
                        if body.get("drop_next_result") is True:
                            hub.fault_drop_results += 1
                        self._send_json(200, {"ok": True, "drop_results": hub.fault_drop_results})
                    return
            self._send_json(404, {"ok": False, "error": "not_found"})

    return Handler


class ReusableThreadingHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def verify_existing_hub(port: int, control_token: str, instance_id: str) -> dict | None:
    challenge = secrets.token_hex(16)
    h = probe_health(port, timeout=0.4, challenge=challenge)
    if not h:
        return None
    if (h.get("service") != SERVICE or h.get("protocol") != PROTOCOL_VERSION
            or h.get("instance_id") != instance_id
            or h.get("challenge") != challenge
            or h.get("proof") != health_proof(control_token, challenge)):
        return None
    return h


def cmd_serve(args: argparse.Namespace) -> int:
    state_path = normalize_state_path(args.state_file)
    try:
        raw_state = state_path.read_text(encoding="utf-8")
    except FileNotFoundError:
        print("FAIL missing_state_file: run setup or install first", file=sys.stderr)
        return 2
    except OSError as exc:
        print(f"FAIL state_unreadable:{exc}", file=sys.stderr)
        return 2
    ok, reason = file_private_ok(state_path)
    if not ok:
        print(f"FAIL insecure_state_file:{reason}", file=sys.stderr)
        return 2
    dir_ok, dir_reason = dir_private_ok(state_path.parent)
    if not dir_ok:
        print(f"FAIL insecure_state_directory:{dir_reason}", file=sys.stderr)
        return 2
    try:
        configuration = json.loads(raw_state)
    except Exception as exc:
        print(f"FAIL state_corrupt:{exc}", file=sys.stderr)
        return 2
    if not isinstance(configuration, dict) or not all(
        configuration.get(k) for k in ("port", "bootstrap_token", "control_token")
    ):
        print("FAIL state_corrupt: missing required fields; run setup first", file=sys.stderr)
        return 2
    port = int(configuration["port"])
    instance_id = str(configuration.get("instance_id") or "")
    control_token = str(configuration["control_token"])

    serve_lock = FileLock(lock_paths(state_path)[1])
    deadline = time.monotonic() + max(0.0, args.lock_wait_ms / 1000.0)
    acquired = False
    while True:
        if serve_lock.try_acquire():
            acquired = True
            break
        existing = verify_existing_hub(port, control_token, instance_id) if instance_id else None
        if existing is not None:
            print(f"ALREADY_RUNNING pid={existing.get('pid')} port={port}", flush=True)
            return 0
        if time.monotonic() >= deadline:
            print("FAIL lock_held: another process holds the serve lock; refusing to interfere", file=sys.stderr)
            return 3
        time.sleep(0.05)
    try:
        hub = Hub(configuration, test_faults=bool(args.test_faults),
                  managed=bool(args.managed), legacy_compat=bool(args.legacy_compat),
                  state_path=state_path)
        try:
            server = ReusableThreadingHTTPServer(("127.0.0.1", port), make_handler(hub))
        except OSError as exc:
            if exc.errno in (errno.EADDRINUSE, errno.EACCES):
                print(f"FAIL port_in_use: 127.0.0.1:{port} ({exc})", file=sys.stderr)
                return 2
            print(f"FAIL bind_failed:{exc}", file=sys.stderr)
            return 2
        hub.attach_server(server)
        hub.start_janitor()
        rt = {
            "pid": os.getpid(),
            "port": port,
            "protocol": PROTOCOL_VERSION,
            "version": HUB_VERSION,
            "backend": "python",
            "instance_id": instance_id,
            "managed": bool(args.managed),
            "started_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        }
        try:
            write_private(runtime_path(state_path), json.dumps(rt, indent=2) + "\n")
        except OSError as exc:
            print(f"FAIL runtime_write_failed:{exc}", file=sys.stderr)
            try:
                server.server_close()
            except Exception:
                pass
            return 2

        def stop_handler(signum, _frame):
            hub.begin_drain(max(0, args.drain_ms), delay_s=0.0)

        signal.signal(signal.SIGTERM, stop_handler)
        signal.signal(signal.SIGINT, stop_handler)
        print(f"READY 127.0.0.1:{port} pid={os.getpid()} protocol={PROTOCOL_VERSION} backend=python",
              flush=True)
        try:
            server.serve_forever(poll_interval=0.1)
        finally:
            hub.stop_janitor()
            try:
                server.server_close()
            except Exception:
                pass
            try:
                rtp = runtime_path(state_path)
                if rtp.exists():
                    data = json.loads(rtp.read_text(encoding="utf-8"))
                    if data.get("pid") == os.getpid():
                        rtp.unlink()
            except Exception:
                pass
        return 0
    finally:
        serve_lock.release()


def cmd_version(_args: argparse.Namespace) -> int:
    print(json.dumps({
        "ok": True,
        "service": SERVICE,
        "protocol": PROTOCOL_VERSION,
        "version": HUB_VERSION,
        "backend": "python",
        "template_version": TEMPLATE_VERSION,
        "platform": sys.platform,
        "machine": os.uname().machine if hasattr(os, "uname") else "",
    }, ensure_ascii=False))
    return 0


def add_install_args(p: argparse.ArgumentParser) -> None:
    p.add_argument("--state-file", default=None)
    p.add_argument("--plugin-dir", default=None)
    p.add_argument("--marketplace-dir", default=None)
    p.add_argument("--port", type=int, default=None)
    p.add_argument("--claude-sessions-dir", default=None)
    p.add_argument("--claude-config-dir", default=None)
    p.add_argument("--claude-cli", default=None)
    p.add_argument("--rotate", action="store_true")
    p.add_argument("--skip-plugin", action="store_true")
    p.add_argument("--json", action="store_true")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="S2T.nvim Claude Code receiver hub")
    sub = parser.add_subparsers(dest="command", required=True)

    setup = sub.add_parser("setup")
    add_install_args(setup)
    setup.set_defaults(func=cmd_setup)

    serve = sub.add_parser("serve")
    serve.add_argument("--state-file", default=None)
    serve.add_argument("--test-faults", action="store_true")
    serve.add_argument("--managed", action="store_true")
    serve.add_argument("--legacy-compat", action="store_true")
    serve.add_argument("--lock-wait-ms", type=float, default=5000)
    serve.add_argument("--drain-ms", type=int, default=1500)
    serve.set_defaults(func=cmd_serve)

    install = sub.add_parser("install")
    add_install_args(install)
    install.set_defaults(func=cmd_install)

    update = sub.add_parser("update")
    add_install_args(update)
    update.set_defaults(func=cmd_update)

    rotate = sub.add_parser("rotate")
    add_install_args(rotate)
    rotate.set_defaults(func=cmd_rotate)

    uninstall = sub.add_parser("uninstall")
    add_install_args(uninstall)
    uninstall.add_argument("--purge-state", action="store_true")
    uninstall.set_defaults(func=cmd_uninstall)

    version = sub.add_parser("version")
    version.set_defaults(func=cmd_version)

    args = parser.parse_args(argv)
    if args.command == "setup" and not hasattr(args, "rotate"):
        args.rotate = False
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
