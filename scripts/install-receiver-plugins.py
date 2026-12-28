#!/usr/bin/env python3
"""Standalone install/update + verification for S2T receiver plugins.

Installs or refreshes the user-scope Claude Code receiver plugin and the
Pi/OMP receiver extensions without opening Neovim, then verifies the rendered
copies against the current repository templates, permission rules, state
secrets, and a reachable Go hub.

Both this script and the Neovim install commands share the same install
directories, `.s2t-install.json` ownership marker, per-agent secret, and
Go `setup-agent` flow, so running either side is idempotent and never creates
a second copy or rotates an existing agent secret needlessly.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import secrets
import shutil
import stat
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HUB_SCRIPT = ROOT / "lua" / "s2t" / "output" / "claude_receiver_hub.py"
EXT_SOURCE_DIR = ROOT / "receiver" / "extensions"
EXTENSION_VERSION = "1.3.0"
PROTOCOL_VERSION = 2

AGENT_SPECS = {
    "pi": {
        "label": "Pi",
        "entry": "pi.ts",
        "cli_key": "pi_cli",
        "dir_key": "pi_dir",
        "default_cli": "pi",
        "default_dir": "~/.pi/agent/extensions",
    },
    "omp": {
        "label": "OMP",
        "entry": "omp.ts",
        "cli_key": "omp_cli",
        "dir_key": "omp_dir",
        "default_cli": "omp",
        "default_dir": "~/.omp/agent/extensions",
    },
}


class DeployError(Exception):
    def __init__(self, code: str, detail: str | None = None):
        super().__init__(code)
        self.code = code
        self.detail = detail


def load_hub_module():
    spec = importlib.util.spec_from_file_location("s2t_claude_receiver_hub", HUB_SCRIPT)
    if spec is None or spec.loader is None:
        raise DeployError("hub_module_unavailable", str(HUB_SCRIPT))
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


HUB = load_hub_module()


def expand_path(value: str | None) -> str | None:
    if not isinstance(value, str) or value == "":
        return value
    return os.path.expandvars(os.path.expanduser(value))


def read_json(path: Path) -> dict | None:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else None
    except Exception:
        return None


def load_s2t_config(data_dir: Path) -> dict:
    data = read_json(data_dir / "config.json")
    return data if isinstance(data, dict) else {}


def private_mode(path: Path, kind: str, expected: int) -> str | None:
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return "missing"
    except OSError as exc:
        return f"stat_failed:{exc}"
    if stat.S_ISLNK(st.st_mode):
        return "symlink_not_allowed"
    if kind == "dir" and not stat.S_ISDIR(st.st_mode):
        return "not_a_directory"
    if kind == "file" and not stat.S_ISREG(st.st_mode):
        return "not_regular_file"
    if st.st_uid != os.getuid():
        return "not_owned_by_current_user"
    if stat.S_IMODE(st.st_mode) != expected:
        return f"mode_{stat.S_IMODE(st.st_mode):04o}_not_{expected:04o}"
    return None


def validate_go_binary(path: Path) -> dict:
    # Binary trust checks mirror receiver_manager.validate_go_binary: no symlink,
    # regular file owned by current user, not group/world writable, executable.
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        raise DeployError("binary_missing", str(path))
    except OSError as exc:
        raise DeployError("binary_missing", f"{path}: {exc}")
    if stat.S_ISLNK(st.st_mode):
        raise DeployError("binary_untrusted", "symlink_not_allowed")
    if not stat.S_ISREG(st.st_mode):
        raise DeployError("binary_untrusted", "not_regular_file")
    if st.st_uid != os.getuid():
        raise DeployError("binary_untrusted", "not_owned_by_current_user")
    if st.st_mode & 0o022:
        raise DeployError("binary_untrusted", "group_or_world_writable")
    if not (st.st_mode & 0o111):
        raise DeployError("binary_not_executable", "missing_exec_bit")
    try:
        proc = subprocess.run([str(path), "version"], capture_output=True, text=True, timeout=3)
    except subprocess.TimeoutExpired:
        raise DeployError("binary_exec_failed", "version_timeout")
    except OSError as exc:
        raise DeployError("binary_exec_failed", str(exc))
    if proc.returncode != 0:
        detail = ((proc.stderr or "") + " " + (proc.stdout or "")).strip()
        raise DeployError("binary_exec_failed", detail[:200] or f"exit_{proc.returncode}")
    parsed = None
    for line in (proc.stdout or "").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
            if isinstance(obj, dict):
                parsed = obj
        except Exception:
            pass
    if not parsed or parsed.get("ok") is not True or parsed.get("backend") != "go":
        raise DeployError("binary_version_incompatible", "unexpected_backend")
    if int(parsed.get("protocol") or 0) != PROTOCOL_VERSION:
        raise DeployError("binary_version_incompatible", f"protocol_{parsed.get('protocol')}")
    if parsed.get("template_version") != str(HUB.TEMPLATE_VERSION):
        raise DeployError("binary_version_incompatible", f"template_{parsed.get('template_version')}")
    if parsed.get("agent_extension_version") != EXTENSION_VERSION:
        raise DeployError(
            "binary_version_incompatible",
            f"agent_extension_{parsed.get('agent_extension_version')}",
        )
    return parsed


def detect_cli_version(cli: str) -> tuple[str | None, str | None]:
    try:
        proc = subprocess.run([cli, "--version"], capture_output=True, text=True, timeout=5)
    except FileNotFoundError:
        return None, "cli_missing"
    except subprocess.TimeoutExpired:
        return None, "cli_missing"
    except OSError:
        return None, "cli_missing"
    combined = (proc.stdout or "") + "\n" + (proc.stderr or "")
    if proc.returncode != 0:
        if proc.returncode == 127 or "ENOENT" in combined or "No such file" in combined:
            return None, "cli_missing"
        match = re.search(r"(\d+\.\d+\.\d+)", combined)
        if match:
            return match.group(1), None
        return None, "cli_missing"
    match = re.search(r"(\d+\.\d+\.\d+)", combined)
    if not match:
        return None, "cli_version_unparsed"
    return match.group(1), None


def cli_available(cli: str) -> bool:
    if os.sep in cli or (os.altsep and os.altsep in cli):
        path = Path(expand_path(cli) or cli)
        return path.is_file() and os.access(path, os.X_OK)
    return shutil.which(cli) is not None


def read_state(state_file: Path) -> dict:
    ok, reason = HUB.file_private_ok(state_file)
    if not ok:
        raise DeployError("state_invalid", f"{state_file}: {reason}")
    ok_dir, dir_reason = HUB.dir_private_ok(state_file.parent)
    if not ok_dir:
        raise DeployError("state_invalid", f"{state_file.parent}: {dir_reason}")
    data = read_json(state_file)
    if not data:
        raise DeployError("state_corrupt", "invalid_json")
    if int(data.get("protocol") or 0) != PROTOCOL_VERSION:
        raise DeployError("legacy_state", "protocol_missing_or_old")
    for key in ("url", "bootstrap_token", "control_token", "instance_id"):
        if not isinstance(data.get(key), str) or not data.get(key):
            raise DeployError("state_corrupt", f"missing_{key}")
    try:
        data["port"] = int(data["port"])
    except Exception:
        raise DeployError("state_corrupt", "missing_port")
    return data


def read_marker(install_dir: Path, agent: str) -> dict:
    marker_path = install_dir / ".s2t-install.json"
    try:
        st = os.lstat(marker_path)
    except FileNotFoundError:
        raise DeployError("refusing_to_overwrite_non_owned_directory", "marker_missing")
    except OSError:
        raise DeployError("refusing_to_overwrite_non_owned_directory", "marker_missing")
    if not stat.S_ISREG(st.st_mode):
        raise DeployError("refusing_to_overwrite_non_owned_directory", "marker_invalid")
    data = read_json(marker_path)
    if not data:
        raise DeployError("refusing_to_overwrite_non_owned_directory", "marker_invalid")
    if data.get("owned_by") != "s2t-nvim" or data.get("agent") != agent:
        raise DeployError("refusing_to_overwrite_non_owned_directory", "not_owned")
    return data


def check_install_dir_for_write(install_dir: Path, agent: str) -> None:
    try:
        st = os.lstat(install_dir)
    except FileNotFoundError:
        return
    except OSError as exc:
        raise DeployError("write_failed", str(exc))
    if stat.S_ISLNK(st.st_mode):
        raise DeployError("refusing_to_overwrite_non_owned_directory", "install_dir_is_symlink")
    if not stat.S_ISDIR(st.st_mode):
        raise DeployError("refusing_to_overwrite_non_owned_directory", "install_path_not_directory")
    read_marker(install_dir, agent)


def run_setup_agent(ctx: dict, agent: str, rotate: bool) -> tuple[str, str]:
    cmd = [
        str(ctx["go_binary"]), "setup-agent",
        "--state-file", str(ctx["state_file"]),
        "--agent", agent,
        "--json",
    ]
    if not rotate:
        cmd.append("--ensure")
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
    except subprocess.TimeoutExpired:
        raise DeployError("setup_agent_failed", "timeout")
    except OSError as exc:
        raise DeployError("setup_agent_failed", str(exc))
    if proc.returncode != 0:
        detail = ((proc.stderr or "").strip().splitlines() or [""])[0][:240]
        if not rotate and "ensure" in detail and "flag" in detail.lower():
            detail = f"{detail}; rebuild Go hub with scripts/build-receiver-hub.sh"
        raise DeployError("setup_agent_failed", detail or f"exit_{proc.returncode}")
    parsed = None
    for line in (proc.stdout or "").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
            if isinstance(obj, dict):
                parsed = obj
        except Exception:
            pass
    if not parsed:
        raise DeployError("setup_agent_invalid_reply")
    if parsed.get("ok") is not True:
        raise DeployError(str(parsed.get("error") or "setup_agent_failed"), parsed.get("detail"))
    secret = parsed.get("secret")
    if not isinstance(secret, str) or secret == "":
        raise DeployError("setup_agent_missing_secret")
    url = parsed.get("url") if isinstance(parsed.get("url"), str) else ctx.get("url") or ""
    return secret, url


def render_extension(agent: str, url: str, secret: str, client_version: str) -> tuple[str, str]:
    spec = AGENT_SPECS[agent]
    entry_path = EXT_SOURCE_DIR / spec["entry"]
    shared_path = EXT_SOURCE_DIR / "shared.ts"
    if not entry_path.is_file() or not shared_path.is_file():
        raise DeployError("extension_source_missing", str(EXT_SOURCE_DIR))
    replacements = {
        "__S2T_HUB_URL__": url,
        "__S2T_AGENT_SECRET__": secret,
        "__S2T_CLIENT_VERSION__": client_version,
        "__S2T_EXTENSION_VERSION__": EXTENSION_VERSION,
    }
    entry = entry_path.read_text(encoding="utf-8")
    for key, value in replacements.items():
        entry = entry.replace(key, value)
    if "__S2T_" in entry:
        raise DeployError("template_placeholder_unreplaced")
    return entry, shared_path.read_text(encoding="utf-8")


def secret_isolation_check(entry: str, shared: str, marker_text: str, state: dict, agent: str) -> None:
    combined = entry + shared + marker_text
    for key in ("control_token", "bootstrap_token"):
        token = state.get(key)
        if isinstance(token, str) and len(token) >= 8 and token in combined:
            raise DeployError("secret_isolation_violation", f"{key}_leaked")
    for other_agent, other_secret in (state.get("agent_secrets") or {}).items():
        if other_agent == agent:
            continue
        if isinstance(other_secret, str) and len(other_secret) >= 8 and other_secret in combined:
            raise DeployError("secret_isolation_violation", f"{other_agent}_secret_leaked")


def resolve_agent_settings(agent: str, args: argparse.Namespace, ext_cfg: dict) -> dict:
    spec = AGENT_SPECS[agent]
    explicit_cli = getattr(args, spec["cli_key"])
    explicit_dir = getattr(args, spec["dir_key"])
    config_dir = ext_cfg.get(spec["dir_key"])
    config_cli = ext_cfg.get(spec["cli_key"])
    cli = explicit_cli or config_cli or spec["default_cli"]
    if not isinstance(cli, str) or cli == "":
        cli = spec["default_cli"]
    cli = expand_path(cli) or spec["default_cli"]
    env_dir = os.environ.get("PI_CODING_AGENT_DIR")
    if isinstance(explicit_dir, str) and explicit_dir != "":
        base_dir = expand_path(explicit_dir)
    elif isinstance(config_dir, str) and config_dir != "":
        base_dir = expand_path(config_dir)
    elif isinstance(env_dir, str) and env_dir != "":
        raise DeployError(
            "shared_agent_dir_requires_config",
            "PI_CODING_AGENT_DIR is shared by Pi and OMP; set --pi-dir/--omp-dir or "
            "output.cmux.agent_extensions.pi_dir/omp_dir to distinct directories",
        )
    else:
        base_dir = expand_path(spec["default_dir"])
    return {
        "cli": cli,
        "install_dir": str(Path(base_dir) / "s2t-receiver"),
    }


def hub_health(state_file: Path, state: dict) -> tuple[dict | None, str | None]:
    """Probe and verify a reachable hub; returns (health, problem)."""
    port = int(state["port"])
    challenge = secrets.token_hex(16)
    health = HUB.probe_health(port, timeout=0.5, challenge=challenge)
    if not health:
        return None, None
    expected_proof = HUB.health_proof(str(state.get("control_token") or ""), challenge)
    if (health.get("service") != "s2t-claude-receiver"
            or int(health.get("protocol") or 0) != PROTOCOL_VERSION
            or health.get("instance_id") != state.get("instance_id")
            or health.get("challenge") != challenge
            or health.get("proof") != expected_proof):
        return health, "hub_identity_mismatch"
    return health, None


def enable_agent_on_hub(state: dict, agent: str) -> dict:
    health, problem = hub_health(Path(state["state_file"]), state)
    if problem:
        return {"error": "hub_identity_mismatch", "detail": problem}
    if health is None:
        return {"skipped": True, "reason": "hub_unavailable"}
    if health.get("backend") != "go":
        return {"error": "active_hub_not_go", "backend": health.get("backend")}
    status, data = HUB.post_signed_json(
        int(state["port"]), "/control/enable_agent", {"agent": agent},
        str(state["control_token"]), timeout=2.5,
    )
    if status == 200 and isinstance(data, dict) and data.get("ok") is True:
        return {"ok": True, "data": data}
    err = data.get("error") if isinstance(data, dict) else None
    if status in (404, 405) or err in ("not_found", "unknown_path"):
        return {"skipped": True, "reason": "active_hub_not_go"}
    return {"error": "hub_control_failed", "detail": f"http_{status}"}


def ensure_state(ctx: dict) -> dict:
    state = read_state(ctx["state_file"])
    state["state_file"] = str(ctx["state_file"])
    return state


def install_agent(agent: str, ctx: dict) -> dict:
    spec = AGENT_SPECS[agent]
    settings = ctx["agent_settings"][agent]
    install_dir = Path(settings["install_dir"])
    cli_version, verr = detect_cli_version(settings["cli"])
    if verr:
        raise DeployError(verr, settings["cli"])

    check_install_dir_for_write(install_dir, agent)
    validate_go_binary(ctx["go_binary"])
    state = ensure_state(ctx)
    existing_secret = (state.get("agent_secrets") or {}).get(agent)

    secret = existing_secret if isinstance(existing_secret, str) and existing_secret else None
    hub_url = state.get("url") or ""
    if ctx["rotate"] or not secret:
        # Generate/create or force-rotate through the Go CLI (which takes the
        # same state init lock as the Neovim install path).
        secret, hub_url = run_setup_agent(ctx, agent, rotate=ctx["rotate"])
        state = ensure_state(ctx)
    else:
        # Reuse the existing secret; still call setup-agent --ensure so both
        # sides share lock/validation and remain consistent.
        try:
            secret, fresh_url = run_setup_agent(ctx, agent, rotate=False)
            hub_url = fresh_url or hub_url
            state = ensure_state(ctx)
        except DeployError as exc:
            detail = (exc.detail or "").lower()
            if not (exc.code == "setup_agent_failed" and "ensure" in detail and "flag" in detail):
                raise
            # Older Go binary without --ensure: keep the already-valid secret.
            secret = existing_secret
    if not isinstance(secret, str) or secret == "":
        raise DeployError("setup_agent_missing_secret")
    if not isinstance(hub_url, str) or hub_url == "":
        raise DeployError("missing_hub_url")

    entry, shared = render_extension(agent, hub_url, secret, cli_version)
    secret_isolation_check(entry, shared, "", state, agent)

    parent = install_dir.parent
    try:
        parent.mkdir(parents=True, exist_ok=True)
        install_dir.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        raise DeployError("write_failed", str(exc))
    try:
        os.chmod(install_dir, 0o700)
    except OSError as exc:
        raise DeployError("write_failed", str(exc))
    try:
        HUB.write_private(install_dir / "index.ts", entry)
        HUB.write_private(install_dir / "shared.ts", shared)
        marker = {
            "owned_by": "s2t-nvim",
            "agent": agent,
            "template_version": EXTENSION_VERSION,
            "client_version": cli_version,
            "installed_at": int(time.time()),
        }
        marker_text = json.dumps(marker, ensure_ascii=False) + "\n"
        secret_isolation_check(entry, shared, marker_text, state, agent)
        HUB.write_private(install_dir / ".s2t-install.json", marker_text)
    except OSError as exc:
        raise DeployError("write_failed", str(exc))
    for kind, path, mode in (
        ("dir", install_dir, 0o700),
        ("file", install_dir / "index.ts", 0o600),
        ("file", install_dir / "shared.ts", 0o600),
        ("file", install_dir / ".s2t-install.json", 0o600),
    ):
        reason = private_mode(path, kind, mode)
        if reason:
            raise DeployError("permissions_not_private", f"{path}: {reason}")

    hub_result = enable_agent_on_hub(state, agent)
    result = {
        "status": "ok",
        "agent": agent,
        "label": spec["label"],
        "install_dir": str(install_dir),
        "client_version": cli_version,
        "template_version": EXTENSION_VERSION,
        "hub": hub_result,
        "secret_reused": bool(existing_secret and not ctx["rotate"]),
    }
    if hub_result.get("error"):
        result["warning"] = hub_result["error"]
        result["hub_error"] = hub_result.get("detail") or hub_result["error"]
    return result


def verify_claude(ctx: dict) -> dict:
    state = ensure_state(ctx)
    ns = argparse.Namespace(
        state_file=str(ctx["state_file"]),
        plugin_dir=None,
        marketplace_dir=str(ctx["marketplace_dir"]) if ctx["marketplace_dir"] else None,
        port=None,
        claude_sessions_dir=None,
        claude_config_dir=ctx["claude_config_dir"],
        claude_cli=ctx["claude_cli"],
        rotate=False,
        skip_plugin=True,
        json=True,
    )
    info, err, detail = HUB.installed_plugin_info(ns)
    if info is None:
        raise DeployError("installed_plugin_not_visible", err or detail or "plugin_list_unavailable")
    install_path = info.get("installPath") or info.get("install_path")
    if not install_path:
        cfg_dir = ctx["claude_config_dir"] or str(Path.home() / ".claude")
        reg = read_json(Path(cfg_dir) / "plugins" / "installed_plugins.json") or {}
        for entry in (reg.get("plugins") or {}).get("s2t-claude-receiver@s2t-local", []):
            if isinstance(entry, dict) and entry.get("installPath"):
                install_path = entry["installPath"]
                break
    if not install_path:
        raise DeployError("install_path_unavailable")
    install_path = Path(install_path)

    ok_tree, tree_reason = HUB.verify_private_tree(install_path)
    if not ok_tree:
        raise DeployError("insecure_installed_copy", tree_reason)
    template = HUB.template_dir()
    expected_files = {}
    for root, _dirs, files in os.walk(template):
        for name in files:
            src = Path(root) / name
            rel = src.relative_to(template)
            if rel.as_posix() == "hooks/receiver.js":
                text = src.read_text(encoding="utf-8")
                text = text.replace("__S2T_HUB_URL__", str(state["url"]))
                text = text.replace("__S2T_BOOTSTRAP_TOKEN__", str(state["bootstrap_token"]))
                text = text.replace("__S2T_TEMPLATE_VERSION__", str(HUB.TEMPLATE_VERSION))
                expected_files[rel] = text.encode("utf-8")
            else:
                expected_files[rel] = src.read_bytes()
    for rel, expected in expected_files.items():
        dst = install_path / rel
        if not dst.is_file() or dst.is_symlink():
            raise DeployError("installed_copy_missing_file", str(rel))
        if dst.read_bytes() != expected:
            raise DeployError("installed_copy_mismatch", str(rel))
    marker = read_json(install_path / ".s2t-install.json") or {}
    if marker.get("owned_by") != "s2t-claude-receiver":
        raise DeployError("installed_copy_marker_invalid", "owned_by")

    market_dir = Path(ctx["marketplace_dir"]) if ctx["marketplace_dir"] else Path(state["state_file"]).parent / "claude-receiver-marketplace"
    if not market_dir.is_dir():
        raise DeployError("marketplace_missing", str(market_dir))
    ok_mkt, mkt_reason = HUB.verify_private_tree(market_dir)
    if not ok_mkt:
        raise DeployError("insecure_marketplace", mkt_reason)
    mkt_plugin = market_dir / "plugins" / "s2t-claude-receiver"
    for rel, expected in expected_files.items():
        dst = mkt_plugin / rel
        if not dst.is_file() or dst.is_symlink() or dst.read_bytes() != expected:
            raise DeployError("marketplace_mismatch", str(rel))

    warnings = []
    health, problem = hub_health(Path(state["state_file"]), state)
    if problem:
        raise DeployError(problem, "hub identity check failed")
    if health is None:
        warnings.append("hub_unreachable")
    return {
        "status": "ok",
        "agent": "claude",
        "install_path": str(install_path),
        "marketplace_dir": str(market_dir),
        "template_version": str(HUB.TEMPLATE_VERSION),
        "protocol": PROTOCOL_VERSION,
        "warnings": warnings,
    }


def verify_agent(agent: str, ctx: dict) -> dict:
    spec = AGENT_SPECS[agent]
    settings = ctx["agent_settings"][agent]
    install_dir = Path(settings["install_dir"])
    cli_version, verr = detect_cli_version(settings["cli"])
    if verr:
        raise DeployError(verr, settings["cli"])
    validate_go_binary(ctx["go_binary"])
    state = ensure_state(ctx)
    secret = (state.get("agent_secrets") or {}).get(agent)
    if not isinstance(secret, str) or secret == "":
        raise DeployError("agent_secret_missing", agent)
    marker = read_marker(install_dir, agent)
    if marker.get("template_version") != EXTENSION_VERSION:
        raise DeployError("template_version_mismatch", str(marker.get("template_version")))
    # Client versions are diagnostic metadata only. A client upgrade does not
    # invalidate the install when the extension template is current; re-running
    # install refreshes the recorded diagnostic value.
    installed_client_version = marker.get("client_version")
    if not isinstance(installed_client_version, str) or installed_client_version == "":
        installed_client_version = cli_version
    client_version_stale = installed_client_version != cli_version
    for kind, path, mode in (
        ("dir", install_dir, 0o700),
        ("file", install_dir / "index.ts", 0o600),
        ("file", install_dir / "shared.ts", 0o600),
        ("file", install_dir / ".s2t-install.json", 0o600),
    ):
        reason = private_mode(path, kind, mode)
        if reason:
            raise DeployError("permissions_not_private", f"{path}: {reason}")
    expected_entry, expected_shared = render_extension(agent, str(state["url"]), secret,
                                                       installed_client_version)
    actual_entry = (install_dir / "index.ts").read_text(encoding="utf-8")
    actual_shared = (install_dir / "shared.ts").read_text(encoding="utf-8")
    if actual_shared != expected_shared:
        raise DeployError("shared_copy_mismatch", str(install_dir / "shared.ts"))
    if actual_entry != expected_entry:
        raise DeployError("installed_copy_mismatch", str(install_dir / "index.ts"))
    marker_text = (install_dir / ".s2t-install.json").read_text(encoding="utf-8")
    secret_isolation_check(actual_entry, actual_shared, marker_text, state, agent)

    warnings = []
    if client_version_stale:
        warnings.append("client_version_stale")
    health, problem = hub_health(Path(state["state_file"]), state)
    if problem:
        raise DeployError(problem, "hub identity check failed")
    if health is None:
        warnings.append("hub_unreachable")
    else:
        if health.get("backend") != "go":
            raise DeployError("active_hub_not_go", str(health.get("backend")))
        if "multi_agent_v1" not in (health.get("capabilities") or []):
            raise DeployError("hub_multi_agent_unsupported")
        hub_template = health.get("template_version")
        if hub_template != str(HUB.TEMPLATE_VERSION):
            raise DeployError("hub_template_version_mismatch", str(hub_template))
        hub_extension = health.get("agent_extension_version")
        if hub_extension != EXTENSION_VERSION:
            raise DeployError("hub_extension_version_mismatch", str(hub_extension))
    return {
        "status": "ok",
        "agent": agent,
        "label": spec["label"],
        "install_dir": str(install_dir),
        "client_version": cli_version,
        "template_version": EXTENSION_VERSION,
        "warnings": warnings,
    }


def install_claude(ctx: dict) -> dict:
    ns = argparse.Namespace(
        state_file=str(ctx["state_file"]),
        plugin_dir=None,
        marketplace_dir=str(ctx["marketplace_dir"]) if ctx["marketplace_dir"] else None,
        port=None,
        claude_sessions_dir=None,
        claude_config_dir=ctx["claude_config_dir"],
        claude_cli=ctx["claude_cli"],
        rotate=False,
        skip_plugin=True,
        json=True,
    )
    code, result = HUB.install_or_update(ns, rotate=False)
    if code != 0:
        if isinstance(result, str):
            raise DeployError("claude_plugin_update_failed", result[:300])
        raise DeployError("claude_plugin_update_failed", str(result))
    assert isinstance(result, dict)
    return {
        "status": "ok",
        "agent": "claude",
        "install_path": result.get("install_path"),
        "marketplace_dir": result.get("marketplace_dir"),
        "template_version": result.get("template_version"),
        "protocol": result.get("protocol"),
        "refreshed": result.get("refreshed"),
        "rotated": result.get("rotated"),
        "restart_required": result.get("restart_required"),
    }


def build_context(args: argparse.Namespace) -> dict:
    data_dir = Path(expand_path(args.data_dir or os.environ.get("S2T_DATA_DIR"))
                    or HUB.default_data_dir())
    cfg = load_s2t_config(data_dir)
    out = cfg.get("output") if isinstance(cfg.get("output"), dict) else {}
    cmux = out.get("cmux") if isinstance(out.get("cmux"), dict) else {}
    receiver_cfg = cmux.get("claude_receiver") if isinstance(cmux.get("claude_receiver"), dict) else {}
    ext_cfg = cmux.get("agent_extensions") if isinstance(cmux.get("agent_extensions"), dict) else {}

    state_file = Path(expand_path(
        args.state_file
        or receiver_cfg.get("state_file")
        or str(data_dir / "claude-receiver.json")
    ))
    marketplace_dir = expand_path(
        args.marketplace_dir or receiver_cfg.get("marketplace_dir") or None
    )
    go_binary = Path(expand_path(
        args.go_binary
        or receiver_cfg.get("go_binary")
        or str(data_dir / "bin" / "s2t-receiver-hub")
    ))
    claude_cli = expand_path(
        args.claude_cli
        or receiver_cfg.get("claude_cli")
        or os.environ.get("S2T_CLAUDE_CLI")
        or "claude"
    ) or "claude"
    return {
        "data_dir": data_dir,
        "config": cfg,
        "ext_cfg": ext_cfg,
        "state_file": state_file,
        "marketplace_dir": marketplace_dir,
        "go_binary": go_binary,
        "claude_cli": claude_cli,
        "claude_config_dir": expand_path(args.claude_config_dir or receiver_cfg.get("claude_config_dir") or None),
        "rotate": bool(args.rotate),
        "agent_settings": {},
    }


def select_agents(ctx: dict, args: argparse.Namespace, report: dict) -> list[str]:
    if args.agents:
        selected = [x.strip() for x in args.agents.split(",") if x.strip()]
        for agent in selected:
            if agent not in ("claude", "pi", "omp"):
                raise DeployError("invalid_agent", agent)
        return selected
    selected: list[str] = []
    claude_cli = ctx["claude_cli"]
    if not cli_available(claude_cli):
        fallback = Path.home() / ".local" / "bin" / "claude"
        if cli_available(str(fallback)):
            ctx["claude_cli"] = str(fallback)
            claude_cli = ctx["claude_cli"]
    if cli_available(claude_cli):
        selected.append("claude")
    else:
        report.setdefault("skipped", {})["claude"] = {"reason": "cli_missing", "cli": claude_cli}
    for agent in ("pi", "omp"):
        settings = resolve_agent_settings(agent, args, ctx["ext_cfg"])
        ctx["agent_settings"][agent] = settings
        if cli_available(settings["cli"]):
            selected.append(agent)
        else:
            nested = report.setdefault("skipped", {})
            nested[agent] = {"reason": "cli_missing", "cli": settings["cli"]}
    return selected


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Install/update and verify S2T receiver plugins (Claude, Pi, OMP).",
    )
    parser.add_argument("--agents", default=None,
                        help="comma-separated subset of claude,pi,omp (default: claude + available clients)")
    parser.add_argument("--verify-only", action="store_true",
                        help="verify installed copies without installing or updating")
    parser.add_argument("--json", action="store_true", help="emit machine-readable JSON")
    parser.add_argument("--rotate", action="store_true",
                        help="rotate Pi/OMP agent install secret instead of reusing it")
    parser.add_argument("--data-dir", default=None, help="S2T data directory")
    parser.add_argument("--state-file", default=None, help="Claude receiver hub state file")
    parser.add_argument("--marketplace-dir", default=None, help="Claude plugin local marketplace directory")
    parser.add_argument("--go-binary", default=None, help="Go receiver hub binary")
    parser.add_argument("--claude-cli", default=None, help="Claude Code CLI path")
    parser.add_argument("--claude-config-dir", default=None, help="Claude config directory")
    parser.add_argument("--pi-cli", default=None, help="Pi CLI path")
    parser.add_argument("--pi-dir", default=None, help="Pi extensions base directory")
    parser.add_argument("--omp-cli", default=None, help="OMP CLI path")
    parser.add_argument("--omp-dir", default=None, help="OMP extensions base directory")
    parser.add_argument("--constants-json", action="store_true",
                        help="print receiver template/extension constants as JSON and exit")
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    if getattr(args, "constants_json", False):
        print(json.dumps({
            "ok": True,
            "template_version": str(HUB.TEMPLATE_VERSION),
            "extension_version": EXTENSION_VERSION,
            "protocol_version": PROTOCOL_VERSION,
            "service": "s2t-receiver-constants",
        }, ensure_ascii=False))
        return 0
    report = {"ok": True, "mode": "verify" if args.verify_only else "install",
              "installed": {}, "verified": {}, "skipped": {}, "errors": {}}
    try:
        ctx = build_context(args)
        selected = select_agents(ctx, args, report)
        for agent in selected:
            if agent in AGENT_SPECS:
                ctx["agent_settings"][agent] = resolve_agent_settings(agent, args, ctx["ext_cfg"])

        for agent in selected:
            try:
                if args.verify_only:
                    pass
                elif agent == "claude":
                    report["installed"]["claude"] = install_claude(ctx)
                else:
                    result = install_agent(agent, ctx)
                    report["installed"][agent] = result
                    if result.get("hub") and result["hub"].get("skipped"):
                        report.setdefault("warnings", []).append(
                            f"{agent}: hub_skipped:{(result['hub'].get('reason') or '')}"
                        )
            except DeployError as exc:
                report["installed"].setdefault(agent, {})
                report["installed"][agent].update({
                    "status": "failed", "error": exc.code, "detail": exc.detail,
                })
                report["ok"] = False
                report["errors"][agent] = {"error": exc.code, "detail": exc.detail}

        to_verify = [agent for agent in selected
                     if args.verify_only or report["installed"].get(agent, {}).get("status") == "ok"]
        for agent in to_verify:
            try:
                if agent == "claude":
                    report["verified"]["claude"] = verify_claude(ctx)
                else:
                    if agent not in ctx["agent_settings"]:
                        ctx["agent_settings"][agent] = resolve_agent_settings(agent, args, ctx["ext_cfg"])
                    report["verified"][agent] = verify_agent(agent, ctx)
            except DeployError as exc:
                report["verified"][agent] = {
                    "status": "failed", "error": exc.code, "detail": exc.detail,
                }
                report["ok"] = False
                report["errors"].setdefault(agent, {"error": exc.code, "detail": exc.detail})
    except DeployError as exc:
        report["ok"] = False
        report["errors"]["script"] = {"error": exc.code, "detail": exc.detail}

    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    else:
        print(f"S2T receiver deploy ({report['mode']})")
        for agent, res in report.get("installed", {}).items():
            if res.get("status") == "ok":
                extra = res.get("install_path") or res.get("install_dir") or ""
                if res.get("warning"):
                    extra += f" (warning: {res['warning']})"
                print(f"  [install] {agent}: OK {extra}")
            elif res:
                print(f"  [install] {agent}: FAIL {res.get('error')}"
                      + (f" ({res.get('detail')})" if res.get("detail") else ""))
        for agent, info in report.get("skipped", {}).items():
            print(f"  [skip] {agent}: {info.get('reason')} ({info.get('cli', '')})")
        for agent, res in report.get("verified", {}).items():
            if res.get("status") == "ok":
                warn = ""
                if res.get("warnings"):
                    warn = " warnings=" + ",".join(res["warnings"])
                target = res.get("install_path") or res.get("install_dir") or ""
                print(f"  [verify] {agent}: OK {target}{warn}")
            else:
                print(f"  [verify] {agent}: FAIL {res.get('error')}"
                      + (f" ({res.get('detail')})" if res.get("detail") else ""))
        if report.get("errors", {}).get("script"):
            err = report["errors"]["script"]
            print(f"  [error] {err.get('error')}"
                  + (f" ({err.get('detail')})" if err.get("detail") else ""))
        if report["ok"]:
            print("RESULT OK")
        else:
            print("RESULT FAILED")
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
