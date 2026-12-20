"""Inspect the cmux 2.x CLI app-control RPC against a private fake socket.

Never touches a live cmux session or target: a temporary unix socket answers
the CLI's system.ping handshake and the following app RPC method, and the
probe asserts the request method/params the CLI emits for the commands the
plugin uses (identify, window list, action run triggerFlash).
"""
import json
import os
import shutil
import socket
import subprocess
import tempfile

CMUX = (os.environ.get("CMUX_TUI_CLI")
        or shutil.which("cmux")
        or "/Applications/cmux.app/Contents/Resources/bin/cmux")


def probe_env() -> dict:
    env = dict(os.environ)
    for key in ("CMUX_SOCKET_PATH", "CMUX_TUI_SOCKET"):
        env.pop(key, None)
    env["CMUX_TUI_TERMINAL_ID"] = "term_probe"
    env["CMUX_WORKSPACE_ID"] = "ws_probe"
    return env


def capture(server, path, arguments, env, main_result=None):
    cmd = [CMUX, "--socket", path, "--json", *arguments]
    with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, env=env) as proc:
        requests = []
        conn, _ = server.accept()
        with conn:
            conn.settimeout(3)
            with conn.makefile("rb") as stream:
                try:
                    for _ in range(2):
                        line = stream.readline()
                        if not line:
                            break
                        request = json.loads(line)
                        requests.append(request)
                        if request.get("method") == "system.ping":
                            result = {"pong": True}
                        else:
                            result = main_result or {}
                        reply = {"id": request.get("id"), "ok": True, "result": result}
                        conn.sendall((json.dumps(reply) + "\n").encode())
                        if request.get("method") != "system.ping":
                            break
                except Exception:
                    pass
            try:
                stdout, stderr = proc.communicate(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                stdout, stderr = proc.communicate()
        if proc.returncode:
            raise RuntimeError(
                f"CLI did not accept fake RPC reply (rc={proc.returncode}): {stderr.strip()}")
        return requests, stdout


def main():
    env = probe_env()
    cases = [
        (["identify"], "system.identify", {"caller": {"terminal_id": "term_probe"}}),
        (["window", "list"], "snapshot.get", {"windows": []}),
        (["action", "run", "triggerFlash", "--target", "pane_probe"],
         "action.run", {"ran": True}),
    ]
    with tempfile.TemporaryDirectory(dir="/tmp") as root, socket.socket(socket.AF_UNIX) as server:
        path = root + "/probe.sock"
        server.bind(path)
        server.listen()
        server.settimeout(3)
        for arguments, expected_method, main_result in cases:
            requests, stdout = capture(server, path, arguments, env, main_result)
            if len(requests) < 2:
                raise RuntimeError(f"expected ping + {expected_method} for {arguments}: {requests}")
            ping, request = requests[0], requests[1]
            if ping.get("method") != "system.ping" or ping.get("params") != {}:
                raise RuntimeError(f"unexpected handshake for {arguments}: {ping}")
            if request.get("method") != expected_method:
                raise RuntimeError(
                    f"expected method {expected_method} for {arguments}, got {request.get('method')}")
            params = request.get("params") or {}
            caller = params.get("caller") or {}
            if caller.get("terminal_id") != "term_probe":
                raise RuntimeError(f"caller terminal id missing for {arguments}: {params}")
            if expected_method == "action.run":
                if params.get("action") != "triggerFlash" or params.get("target") != "pane_probe":
                    raise RuntimeError(f"action.run target mismatch: {params}")
                print("action run triggerFlash", expected_method, "target matched")
            else:
                print(" ".join(arguments), expected_method, "caller matched")
            if stdout.strip():
                json.loads(stdout)


if __name__ == "__main__":
    main()
