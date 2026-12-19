#!/usr/bin/env python3
"""Minimal fake Claude Code CLI for isolated receiver-plugin install tests.

Implements the plugin marketplace/install/list/uninstall/validate subcommands
used by the local receiver installer without touching the network or any real
Claude configuration. State lives under CLAUDE_CONFIG_DIR (or HOME/.claude).
"""
from __future__ import annotations

import json
import os
import shutil
import sys
from pathlib import Path


def cfg_dir() -> Path:
    return Path(os.environ.get("CLAUDE_CONFIG_DIR") or (Path.home() / ".claude"))


def state_path() -> Path:
    return cfg_dir() / "plugins" / "fake-claude-state.json"


def read_state() -> dict:
    try:
        return json.loads(state_path().read_text(encoding="utf-8"))
    except Exception:
        return {}


def write_state(state: dict) -> None:
    p = state_path()
    p.parent.mkdir(parents=True, exist_ok=True)
    tmp = p.with_name(p.name + ".tmp")
    tmp.write_text(json.dumps(state, indent=2), encoding="utf-8")
    os.replace(tmp, p)


def emit_ok(obj: dict | None = None) -> int:
    print(json.dumps(obj if obj is not None else {"ok": True}))
    return 0


def main(argv: list[str]) -> int:
    if len(argv) < 2 or argv[0] != "plugin":
        return emit_ok({})
    sub = argv[1]
    args = argv[2:]
    state = read_state()
    if sub == "validate":
        path = Path(args[0]) if args else Path(".")
        ok = (path / "hooks" / "receiver.js").is_file()
        print(json.dumps({"success": ok}))
        return 0 if ok else 1
    if sub == "marketplace":
        action = args[0] if args else ""
        if action == "list":
            items = []
            if state.get("marketplace"):
                items.append({"name": "s2t-local", "path": state["marketplace"]})
            print(json.dumps({"marketplaces": items}))
            return 0
        if action == "add":
            state["marketplace"] = args[1] if len(args) > 1 else ""
            write_state(state)
            return emit_ok()
        if action == "update":
            return emit_ok()
        if action == "remove":
            state.pop("marketplace", None)
            write_state(state)
            return emit_ok()
        return emit_ok()
    if sub == "list":
        plugins = []
        install_path = state.get("install_path")
        if install_path and Path(install_path).is_dir():
            plugins.append({
                "id": "s2t-claude-receiver@s2t-local",
                "installPath": install_path,
                "scope": "user",
                "version": "0.4.0",
            })
        print(json.dumps({"plugins": plugins}))
        return 0
    if sub == "install":
        mkt = state.get("marketplace")
        if not mkt:
            sys.stderr.write("marketplace not found\n")
            return 1
        src = Path(mkt) / "plugins" / "s2t-claude-receiver"
        if not src.is_dir():
            sys.stderr.write("plugin source not found\n")
            return 1
        version = "0.0.0"
        try:
            meta = json.loads((src / ".claude-plugin" / "plugin.json").read_text(encoding="utf-8"))
            version = meta.get("version") or version
        except Exception:
            pass
        dst = cfg_dir() / "plugins" / "cache" / "s2t-local" / "s2t-claude-receiver" / version
        if dst.exists():
            shutil.rmtree(dst)
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(src, dst)
        for dirpath, _, filenames in os.walk(dst):
            base = Path(dirpath)
            os.chmod(base, 0o700)
            for name in filenames:
                os.chmod(base / name, 0o600)
        state["install_path"] = str(dst)
        write_state(state)
        return emit_ok({"id": "s2t-claude-receiver@s2t-local", "installPath": str(dst)})
    if sub == "uninstall":
        install_path = state.get("install_path")
        if install_path and Path(install_path).is_dir():
            shutil.rmtree(install_path)
        state.pop("install_path", None)
        write_state(state)
        return emit_ok()
    return emit_ok()


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
