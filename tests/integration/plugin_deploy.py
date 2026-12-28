#!/usr/bin/env python3
"""Offline tests for standalone receiver plugin deployment and state safety."""
from __future__ import annotations

import json
import os
import socket
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HUB_SCRIPT = ROOT / "lua" / "s2t" / "output" / "claude_receiver_hub.py"
DEPLOY_SCRIPT = ROOT / "scripts" / "install-receiver-plugins.py"
FAKE_GO = '''#!/usr/bin/env python3
import json, os, secrets, sys, tempfile
args = sys.argv[1:]
if args and args[0] == "version":
    print(json.dumps({
        "ok": True, "backend": "go", "protocol": 2, "version": "2.2.0",
        "template_version": "0.5.0", "agent_extension_version": "1.3.0",
    }))
    raise SystemExit(0)
if not args or args[0] != "setup-agent":
    raise SystemExit(2)
opts = {}
i = 1
while i < len(args):
    key = args[i]
    if key.startswith("--"):
        name = key[2:]
        if name in ("ensure", "remove", "json"):
            opts[name] = True
            i += 1
        else:
            opts[name] = args[i + 1]
            i += 2
    else:
        i += 1
state_path = opts["state-file"]
agent = opts["agent"]
state = json.loads(open(state_path, encoding="utf-8").read())
secrets_map = state.get("agent_secrets") or {}
if opts.get("remove"):
    secrets_map.pop(agent, None)
    secret = ""
else:
    if opts.get("ensure") and secrets_map.get(agent):
        secret = secrets_map[agent]
    else:
        secret = "FAKE-" + agent + "-" + secrets.token_hex(8)
        secrets_map[agent] = secret
state["agent_secrets"] = secrets_map
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(state_path))
with os.fdopen(fd, "w", encoding="utf-8") as f:
    f.write(json.dumps(state, indent=2) + "\\n")
os.chmod(tmp, 0o600)
os.replace(tmp, state_path)
reply = {"ok": True, "agent": agent, "state_file": state_path,
         "configured": not opts.get("remove"), "removed": bool(opts.get("remove")),
         "url": state.get("url")}
if secret:
    reply["secret"] = secret
print(json.dumps(reply))
'''


def free_port() -> int:
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
    sock.close()
    return port


def run(cmd, **kw):
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=30, **kw)
    return proc


def write_private(path: Path, text: str) -> None:
    path.write_text(text, encoding="utf-8")
    os.chmod(path, 0o600)


def test_state_preservation(tmp: Path) -> None:
    state = tmp / "state.json"
    port = free_port()
    base = [sys.executable, str(HUB_SCRIPT), "setup", "--state-file", str(state),
            "--port", str(port), "--skip-plugin"]
    proc = run(base)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    data = json.loads(state.read_text(encoding="utf-8"))
    data["agent_secrets"] = {"omp": "PRESERVE-OMP-SECRET-123456"}
    write_private(state, json.dumps(data, indent=2) + "\n")
    # Ordinary Claude setup/update must keep agent_secrets and existing tokens.
    proc = run(base)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    after_update = json.loads(state.read_text(encoding="utf-8"))
    assert after_update["agent_secrets"] == data["agent_secrets"], after_update
    assert after_update["control_token"] == data["control_token"]
    assert after_update["bootstrap_token"] == data["bootstrap_token"]
    # Claude credential rotation must keep agent_secrets but rotate Claude tokens.
    proc = run(base + ["--rotate"])
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    after_rotate = json.loads(state.read_text(encoding="utf-8"))
    assert after_rotate["agent_secrets"] == data["agent_secrets"], after_rotate
    assert after_rotate["control_token"] != data["control_token"]
    assert after_rotate["bootstrap_token"] != data["bootstrap_token"]
    assert stat.S_IMODE(os.stat(state).st_mode) == 0o600
    # Leave a clean state (no pre-existing secret) for the deploy script test.
    after_rotate.pop("agent_secrets", None)
    write_private(state, json.dumps(after_rotate, indent=2) + "\n")


def test_deploy_script(tmp: Path) -> None:
    state = tmp / "deploy-state.json"
    port = free_port()
    proc = run([sys.executable, str(HUB_SCRIPT), "setup", "--state-file", str(state),
                "--port", str(port), "--skip-plugin"])
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    fake_go = tmp / "fake-go-hub"
    fake_go.write_text(FAKE_GO, encoding="utf-8")
    os.chmod(fake_go, 0o700)
    fake_cli = tmp / "fake-omp"
    fake_cli.write_text("#!/usr/bin/env bash\necho fake-omp/1.2.3\n", encoding="utf-8")
    os.chmod(fake_cli, 0o700)
    omp_ext_dir = tmp / "omp-extensions"
    base_cmd = [
        sys.executable, str(DEPLOY_SCRIPT),
        "--agents", "omp",
        "--data-dir", str(tmp),
        "--state-file", str(state),
        "--go-binary", str(fake_go),
        "--omp-cli", str(fake_cli),
        "--omp-dir", str(omp_ext_dir),
        "--json",
    ]
    proc = run(base_cmd)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    report = json.loads(proc.stdout)
    assert report["ok"] is True, report
    assert report["installed"]["omp"]["status"] == "ok", report
    assert report["verified"]["omp"]["status"] == "ok", report
    assert report["installed"]["omp"]["hub"].get("skipped") is True, report
    install_dir = omp_ext_dir / "s2t-receiver"
    first_state = json.loads(state.read_text(encoding="utf-8"))
    secret = first_state["agent_secrets"]["omp"]
    index_text = (install_dir / "index.ts").read_text(encoding="utf-8")
    assert secret in index_text and "__S2T_" not in index_text
    assert "http://127.0.0.1:" in index_text
    assert (install_dir / "index.ts").stat().st_mode & 0o777 == 0o600
    assert (install_dir / "shared.ts").stat().st_mode & 0o777 == 0o600
    assert (install_dir / ".s2t-install.json").stat().st_mode & 0o777 == 0o600
    assert install_dir.stat().st_mode & 0o777 == 0o700
    assert secret not in (install_dir / ".s2t-install.json").read_text(encoding="utf-8")
    # Re-running the deployment reuses the secret instead of rotating it.
    proc = run(base_cmd)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    second_state = json.loads(state.read_text(encoding="utf-8"))
    assert second_state["agent_secrets"]["omp"] == secret
    verify_cmd = [
        sys.executable, str(DEPLOY_SCRIPT),
        "--agents", "omp", "--verify-only", "--json",
        "--data-dir", str(tmp), "--state-file", str(state),
        "--go-binary", str(fake_go), "--omp-cli", str(fake_cli),
        "--omp-dir", str(omp_ext_dir),
    ]
    # A client CLI upgrade is diagnostic only: verify warns instead of failing
    # until the next install refreshes recorded metadata.
    fake_cli.write_text("#!/usr/bin/env bash\necho fake-omp/1.2.4\n", encoding="utf-8")
    os.chmod(fake_cli, 0o700)
    proc = run(verify_cmd)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    vr = json.loads(proc.stdout)
    assert vr["ok"] is True and vr["verified"]["omp"]["status"] == "ok", vr
    assert "client_version_stale" in (vr["verified"]["omp"].get("warnings") or []), vr
    # Verification catches a modified installed copy.
    (install_dir / "index.ts").write_text(index_text + "\n// tampered\n", encoding="utf-8")
    os.chmod(install_dir / "index.ts", 0o600)
    proc = run(verify_cmd)
    assert proc.returncode != 0, proc.stdout
    vr = json.loads(proc.stdout)
    assert vr["ok"] is False and vr["verified"]["omp"]["error"] == "installed_copy_mismatch", vr
    # Refuses to overwrite a non-owned directory.
    nonowned = tmp / "nonowned"
    (nonowned / "s2t-receiver").mkdir(parents=True)
    (nonowned / "s2t-receiver" / "unrelated.txt").write_text("keep\n", encoding="utf-8")
    proc = run([
        sys.executable, str(DEPLOY_SCRIPT), "--agents", "omp", "--json",
        "--data-dir", str(tmp), "--state-file", str(state),
        "--go-binary", str(fake_go), "--omp-cli", str(fake_cli),
        "--omp-dir", str(nonowned),
    ])
    assert proc.returncode != 0, proc.stdout
    nr = json.loads(proc.stdout)
    assert nr["ok"] is False
    assert nr["installed"]["omp"]["error"] == "refusing_to_overwrite_non_owned_directory", nr
    assert (nonowned / "s2t-receiver" / "unrelated.txt").read_text(encoding="utf-8") == "keep\n"



def test_build_script_target_and_constants(tmp: Path) -> None:
    build_script = ROOT / "scripts" / "build-receiver-hub.sh"
    fakebin = tmp / "fake-go-bin"
    fakebin.mkdir()
    log = tmp / "fake-go.log"
    go = fakebin / "go"
    go.write_text(f"""#!/usr/bin/env python3
import os, sys
with open({str(log)!r}, "a", encoding="utf-8") as f:
    f.write(" ".join(sys.argv[1:]) + " GOOS=" + os.environ.get("GOOS", "") + " GOARCH=" + os.environ.get("GOARCH", "") + "\\n")
if "build" in sys.argv:
    out = sys.argv[sys.argv.index("-o") + 1]
    with open(out, "wb") as f:
        f.write(b"#!/bin/sh\\nexit 0\\n")
    os.chmod(out, 0o700)
raise SystemExit(0)
""", encoding="utf-8")
    os.chmod(go, 0o700)
    out = tmp / "cross-hub"
    env = dict(os.environ)
    env["PATH"] = str(fakebin) + os.pathsep + env.get("PATH", "")
    env["S2T_GO_BINARY"] = str(out)
    env["S2T_GOOS"] = "linux"
    env["S2T_GOARCH"] = "amd64"
    proc = subprocess.run(["bash", str(build_script)], capture_output=True, text=True, timeout=20, env=env)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    assert out.is_file() and out.stat().st_mode & 0o777 == 0o700, proc.stdout
    logged = log.read_text(encoding="utf-8")
    assert "GOOS=linux GOARCH=amd64" in logged, logged
    assert "version" not in logged, "cross-built binary must not be executed locally"
    assert "BUILT" in proc.stdout
    # Installer constants export matches the hub template version used for packaging.
    cproc = subprocess.run([sys.executable, str(ROOT / "scripts" / "install-receiver-plugins.py"),
                            "--constants-json"], capture_output=True, text=True, timeout=10)
    assert cproc.returncode == 0, (cproc.stdout, cproc.stderr)
    constants = json.loads(cproc.stdout.strip().splitlines()[-1])
    assert constants["ok"] is True and constants["template_version"] == "0.5.0", constants
    assert constants["extension_version"], constants


def test_default_agent_selection_no_claude(tmp: Path) -> None:
    base = tmp / "pi-only"
    home = base / "home"
    home.mkdir(parents=True)
    bin_dir = base / "bin"
    bin_dir.mkdir()
    pi_cli = bin_dir / "pi"
    pi_cli.write_text("#!/bin/sh\necho pi/0.73.1\n", encoding="utf-8")
    os.chmod(pi_cli, 0o700)
    state = base / "state.json"
    proc = run([sys.executable, str(HUB_SCRIPT), "setup", "--state-file", str(state),
                "--port", str(free_port()), "--skip-plugin"])
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    fake_go = base / "fake-go-hub"
    fake_go.write_text(FAKE_GO, encoding="utf-8")
    os.chmod(fake_go, 0o700)
    pi_ext_root = base / "pi-extensions"
    env = dict(os.environ)
    env["HOME"] = str(home)
    env["PATH"] = str(bin_dir) + ":/usr/bin:/bin"
    cmd = [
        sys.executable, str(DEPLOY_SCRIPT), "--json",
        "--data-dir", str(base), "--state-file", str(state),
        "--go-binary", str(fake_go), "--pi-dir", str(pi_ext_root),
        "--claude-cli", "claude", "--omp-cli", "omp-missing",
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=30, env=env)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    rep = json.loads(proc.stdout)
    assert rep["ok"] is True, rep
    assert rep["installed"]["pi"]["status"] == "ok", rep
    assert "claude" not in rep["installed"], rep
    assert rep["skipped"]["claude"]["reason"] == "cli_missing", rep
    assert rep["skipped"]["omp"]["reason"] == "cli_missing", rep
    secret1 = json.loads(state.read_text(encoding="utf-8"))["agent_secrets"]["pi"]
    marker = json.loads((pi_ext_root / "s2t-receiver" / ".s2t-install.json").read_text(encoding="utf-8"))
    assert marker["owned_by"] == "s2t-nvim" and marker["agent"] == "pi"
    assert marker["template_version"] == "1.3.0", marker
    assert secret1 not in json.dumps(marker)
    # Default re-run reuses the Pi secret and default verify-only skips missing CLIs cleanly.
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=30, env=env)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    rep2 = json.loads(proc.stdout)
    assert rep2["installed"]["pi"]["secret_reused"] is True, rep2
    secret2 = json.loads(state.read_text(encoding="utf-8"))["agent_secrets"]["pi"]
    assert secret1 == secret2
    vcmd = list(cmd)
    vcmd.insert(2, "--verify-only")
    vproc = subprocess.run(vcmd, capture_output=True, text=True, timeout=30, env=env)
    assert vproc.returncode == 0, (vproc.stdout, vproc.stderr)
    vrep = json.loads(vproc.stdout)
    assert vrep["ok"] is True and vrep["verified"]["pi"]["status"] == "ok", vrep
    assert "claude" not in vrep["verified"], vrep


def main() -> int:
    tmp = Path(tempfile.mkdtemp(prefix="s2t-plugin-deploy-"))
    try:
        test_state_preservation(tmp)
        print("PASS plugin deploy: state_preservation")
        test_deploy_script(tmp)
        print("PASS plugin deploy: deploy_script")
        test_default_agent_selection_no_claude(tmp)
        print("PASS plugin deploy: default_agent_selection_no_claude")
        test_build_script_target_and_constants(tmp)
        print("PASS plugin deploy: build_script_target_and_constants")
    finally:
        import shutil
        shutil.rmtree(tmp, ignore_errors=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
