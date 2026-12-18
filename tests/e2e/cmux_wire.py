"""Inspect the installed CLI against a private fake socket, never a live target."""
import json
import socket
import subprocess
import tempfile
import uuid


def capture(server, path, arguments):
    cmd = ["cmux", "--socket", path, *arguments]
    with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            conn, _ = server.accept()
            with conn:
                conn.settimeout(3)
                with conn.makefile("rb") as stream:
                    request = json.loads(stream.readline(65536))
                reply = {"id": request["id"], "ok": True, "result": {}}
                conn.sendall((json.dumps(reply) + "\n").encode())
            proc.communicate(timeout=3)
            if proc.returncode:
                raise RuntimeError("CLI did not accept fake acknowledgement")
            return request
        finally:
            if proc.poll() is None:
                proc.kill()


def main():
    workspace, surface = str(uuid.uuid4()), str(uuid.uuid4())
    target = ["--workspace", workspace, "--surface", surface]
    sample = "中文\\n第二行\nthird"
    cases = [
        ("trigger-flash", []),
        ("send", [sample]),
        ("send-key", ["enter"]),
    ]
    with tempfile.TemporaryDirectory(dir="/tmp") as root, socket.socket(socket.AF_UNIX) as server:
        path = root + "/probe.sock"
        server.bind(path)
        server.listen()
        server.settimeout(3)
        for command, tail in cases:
            req = capture(server, path, [command, *target, *tail])
            params = req["params"]
            if params.get("workspace_id") != workspace or params.get("surface_id") != surface:
                raise RuntimeError("target mismatch for " + command)
            print(command, req["method"], "target matched")
            if command == "send":
                print("input:", repr(sample), "wire:", repr(params["text"]))
                print("literal preserved:", sample == params["text"])


if __name__ == "__main__":
    main()
