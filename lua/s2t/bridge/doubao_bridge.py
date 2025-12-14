#!/usr/bin/env python3
# -*- coding: utf-8 -*-

import argparse
import base64
import gzip
import hashlib
import json
import os
import select
import socket
import ssl
import struct
import sys
import time
import urllib.parse
import wave


WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def emit_status(msg):
    emit({"type": "status", "message": msg})


def emit_partial(text):
    emit({"type": "partial", "text": text})


def emit_final(text, metadata=None):
    obj = {"type": "final", "text": text}
    if metadata is not None:
        obj["metadata"] = metadata
    emit(obj)


def emit_error(msg):
    emit({"type": "error", "message": msg})


class WebSocketClient:
    def __init__(self, sock):
        self.sock = sock
        self.buf = b""
        self.frag_opcode = None
        self.frag_payload = bytearray()

    def close(self):
        try:
            self.sock.close()
        except Exception:
            pass

    def _read_more(self, timeout):
        r, _, _ = select.select([self.sock], [], [], timeout)
        if not r:
            return False
        try:
            chunk = self.sock.recv(65536)
        except ssl.SSLWantReadError:
            return False
        if not chunk:
            raise ConnectionError("connection closed")
        self.buf += chunk
        return True

    def _ensure(self, n, timeout):
        if timeout is None:
            while len(self.buf) < n:
                self._read_more(None)
            return True

        deadline = time.time() + timeout
        while len(self.buf) < n:
            remaining = max(0.0, deadline - time.time())
            if remaining == 0.0:
                return False
            self._read_more(remaining)
        return True

    def _send_frame(self, opcode, payload=b"", fin=True):
        b1 = (0x80 if fin else 0x00) | (opcode & 0x0F)
        mask_bit = 0x80
        length = len(payload)
        header = bytearray([b1])
        if length < 126:
            header.append(mask_bit | length)
        elif length < (1 << 16):
            header.append(mask_bit | 126)
            header.extend(struct.pack("!H", length))
        else:
            header.append(mask_bit | 127)
            header.extend(struct.pack("!Q", length))

        mask_key = os.urandom(4)
        header.extend(mask_key)
        masked = bytearray(payload)
        for i in range(length):
            masked[i] ^= mask_key[i % 4]

        self.sock.sendall(bytes(header) + bytes(masked))

    def send_binary(self, payload):
        self._send_frame(0x2, payload, fin=True)

    def send_pong(self, payload):
        self._send_frame(0xA, payload, fin=True)

    def recv_message(self, timeout):
        try:
            if not self._ensure(2, timeout):
                return None
        except ConnectionError:
            return None

        b1, b2 = self.buf[0], self.buf[1]
        fin = (b1 & 0x80) != 0
        opcode = b1 & 0x0F
        masked = (b2 & 0x80) != 0
        length = b2 & 0x7F

        pos = 2
        if length == 126:
            if not self._ensure(pos + 2, timeout):
                return None
            length = struct.unpack("!H", self.buf[pos : pos + 2])[0]
            pos += 2
        elif length == 127:
            if not self._ensure(pos + 8, timeout):
                return None
            length = struct.unpack("!Q", self.buf[pos : pos + 8])[0]
            pos += 8

        mask_key = b""
        if masked:
            if not self._ensure(pos + 4, timeout):
                return None
            mask_key = self.buf[pos : pos + 4]
            pos += 4

        if not self._ensure(pos + length, timeout):
            return None

        data = self.buf[pos : pos + length]
        self.buf = self.buf[pos + length :]

        if masked and data:
            unmasked = bytearray(data)
            for i in range(len(unmasked)):
                unmasked[i] ^= mask_key[i % 4]
            data = bytes(unmasked)

        if opcode == 0x9:
            self.send_pong(data)
            return None
        if opcode == 0x8:
            return ("close", data)

        if opcode in (0x1, 0x2) and not fin:
            self.frag_opcode = opcode
            self.frag_payload.extend(data)
            return None
        if opcode == 0x0:
            if self.frag_opcode is None:
                return None
            self.frag_payload.extend(data)
            if fin:
                complete = bytes(self.frag_payload)
                op = self.frag_opcode
                self.frag_opcode = None
                self.frag_payload = bytearray()
                return ("binary" if op == 0x2 else "text", complete)
            return None

        if opcode == 0x2:
            return ("binary", data)
        if opcode == 0x1:
            return ("text", data)
        return None


def ws_connect(url, headers, timeout=10.0):
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme not in ("wss", "ws"):
        raise ValueError("unsupported scheme")

    host = parsed.hostname
    port = parsed.port or (443 if parsed.scheme == "wss" else 80)
    path = parsed.path or "/"
    if parsed.query:
        path += "?" + parsed.query

    raw_sock = socket.create_connection((host, port), timeout=timeout)
    raw_sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

    sock = raw_sock
    if parsed.scheme == "wss":
        ctx = ssl.create_default_context()
        sock = ctx.wrap_socket(raw_sock, server_hostname=host)

    key = base64.b64encode(os.urandom(16)).decode("ascii")
    req_lines = [
        f"GET {path} HTTP/1.1",
        f"Host: {host}",
        "Upgrade: websocket",
        "Connection: Upgrade",
        f"Sec-WebSocket-Key: {key}",
        "Sec-WebSocket-Version: 13",
    ]
    for k, v in headers.items():
        req_lines.append(f"{k}: {v}")
    req_lines.append("\r\n")
    req = "\r\n".join(req_lines).encode("utf-8")
    sock.sendall(req)

    resp = b""
    deadline = time.time() + timeout
    while b"\r\n\r\n" not in resp:
        remaining = max(0.0, deadline - time.time())
        if remaining == 0.0:
            raise TimeoutError("handshake timeout")
        r, _, _ = select.select([sock], [], [], remaining)
        if not r:
            continue
        chunk = sock.recv(4096)
        if not chunk:
            raise ConnectionError("handshake failed: no response")
        resp += chunk

    header_blob, rest = resp.split(b"\r\n\r\n", 1)
    header_text = header_blob.decode("iso-8859-1")
    lines = header_text.split("\r\n")
    status = lines[0]
    if " 101 " not in status:
        raise ConnectionError(f"handshake failed: {status}")
    hdrs = {}
    for line in lines[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            hdrs[k.strip().lower()] = v.strip()

    accept = hdrs.get("sec-websocket-accept")
    expected = base64.b64encode(hashlib.sha1((key + WS_GUID).encode("ascii")).digest()).decode("ascii")
    if accept != expected:
        raise ConnectionError("handshake failed: bad accept key")

    ws = WebSocketClient(sock)
    if rest:
        ws.buf = rest
    return ws


def build_header(message_type, flags, serialization, compression):
    b0 = (0x01 << 4) | 0x01
    b1 = ((message_type & 0x0F) << 4) | (flags & 0x0F)
    b2 = ((serialization & 0x0F) << 4) | (compression & 0x0F)
    return bytes([b0, b1, b2, 0x00])


def build_message(header, seq, payload):
    return header + struct.pack("!i", seq) + struct.pack("!I", len(payload)) + payload


def parse_protocol(msg):
    resp = {
        "code": 0,
        "event": 0,
        "is_last_package": False,
        "payload_msg": None,
    }

    header_size = msg[0] & 0x0F
    message_type = msg[1] >> 4
    flags = msg[1] & 0x0F
    serialization = msg[2] >> 4
    compression = msg[2] & 0x0F

    payload = msg[header_size * 4 :]

    if flags & 0x01:
        if len(payload) >= 4:
            payload = payload[4:]
    if flags & 0x02:
        resp["is_last_package"] = True
    if flags & 0x04:
        if len(payload) >= 4:
            resp["event"] = struct.unpack("!i", payload[:4])[0]
            payload = payload[4:]

    if message_type == 0x09:
        if len(payload) >= 4:
            payload = payload[4:]
    elif message_type == 0x0F:
        if len(payload) >= 8:
            resp["code"] = struct.unpack("!i", payload[:4])[0]
            payload = payload[8:]

    if not payload:
        return resp

    if compression == 0x01:
        try:
            payload = gzip.decompress(payload)
        except Exception:
            if resp["event"] != 150:
                raise
            return resp

    if serialization == 0x01 and payload:
        try:
            resp["payload_msg"] = json.loads(payload.decode("utf-8"))
        except Exception:
            if resp["event"] != 150:
                raise

    return resp


def read_wav_pcm(path):
    with wave.open(path, "rb") as wf:
        channels = wf.getnchannels()
        rate = wf.getframerate()
        width = wf.getsampwidth()
        frames = wf.getnframes()
        pcm = wf.readframes(frames)
        duration = frames / float(rate) if rate else 0.0
        return {
            "channels": channels,
            "rate": rate,
            "width": width,
            "frames": frames,
            "duration": duration,
            "pcm": pcm,
        }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", required=True)
    parser.add_argument("--resource-id", required=True)
    parser.add_argument("--app-key", required=True)
    parser.add_argument("--access-key", required=True)
    parser.add_argument("--request-id", required=True)
    parser.add_argument("--wav", required=True)
    parser.add_argument("--segment-ms", type=int, default=200)
    parser.add_argument("--language", default="auto")
    parser.add_argument("--disable-itn", action="store_true")
    parser.add_argument("--disable-punc", action="store_true")
    args = parser.parse_args()

    try:
        info = read_wav_pcm(args.wav)
        if info["channels"] != 1 or info["rate"] != 16000 or info["width"] != 2:
            raise ValueError(
                f"Unsupported WAV format: channels={info['channels']} rate={info['rate']} width={info['width']}"
            )

        headers = {
            "X-Api-App-Key": args.app_key,
            "X-Api-Access-Key": args.access_key,
            "X-Api-Resource-Id": args.resource_id,
            "X-Api-Request-Id": args.request_id,
        }

        emit_status("Connecting to Doubao server...")
        ws = ws_connect(args.url, headers, timeout=10.0)
        emit_status("Connected, sending configuration...")

        request_cfg = {
            "user": {"uid": "demo_uid"},
            "audio": {"format": "pcm", "codec": "raw", "rate": 16000, "bits": 16, "channel": 1},
            "request": {
                "model_name": "bigmodel",
                "enable_itn": (not args.disable_itn),
                "enable_punc": (not args.disable_punc),
                "enable_ddc": True,
                "show_utterances": True,
                "enable_nonstream": False,
            },
        }
        if args.language and args.language != "auto":
            request_cfg["request"]["language"] = args.language

        seq = 1
        header_cfg = build_header(0x01, 0x01, 0x01, 0x01)
        payload_cfg = gzip.compress(json.dumps(request_cfg).encode("utf-8"))
        ws.send_binary(build_message(header_cfg, seq, payload_cfg))

        emit_status("Config sent, transcribing audio...")

        seq += 1
        segment_size = int((16000 * args.segment_ms * 2) / 1000)
        pcm = info["pcm"]
        segments = [pcm[i : i + segment_size] for i in range(0, len(pcm), segment_size)]

        final_text = ""
        final_received = False
        last_partial = ""

        def handle_binary(payload):
            nonlocal final_text, final_received, last_partial
            resp = parse_protocol(payload)
            if resp.get("event") == 153:
                raise ConnectionError("server connection failed (event 153)")
            if resp.get("code", 0) != 0:
                raise ConnectionError(f"server error code={resp.get('code')}")

            msg = resp.get("payload_msg") or {}
            result = msg.get("result") if isinstance(msg, dict) else None
            if not result:
                return

            if isinstance(result, dict):
                text = result.get("text")
                if text:
                    last_partial = text
                    final_text = text
                    emit_partial(text)
                if resp.get("is_last_package"):
                    final_received = True
            elif isinstance(result, list):
                for item in result:
                    if isinstance(item, dict) and item.get("text"):
                        last_partial = item["text"]
                        final_text = item["text"]
                        emit_partial(item["text"])
                if resp.get("is_last_package"):
                    final_received = True

        for idx, seg in enumerate(segments):
            is_last = idx == (len(segments) - 1)
            flags = 0x03 if is_last else 0x01
            header_audio = build_header(0x02, flags, 0x00, 0x01)
            compressed = gzip.compress(seg)
            this_seq = -seq if is_last else seq
            if not is_last:
                seq += 1
            ws.send_binary(build_message(header_audio, this_seq, compressed))

            # Poll incoming frames briefly for partial updates
            poll_deadline = time.time() + 0.02
            while time.time() < poll_deadline:
                msg = ws.recv_message(0.0)
                if not msg:
                    break
                kind, payload = msg
                if kind == "binary":
                    try:
                        handle_binary(payload)
                    except Exception:
                        raise
                if kind == "close":
                    raise ConnectionError("server closed connection")

            if not is_last:
                time.sleep(args.segment_ms / 1000.0)

        timeout_s = 60.0 + (info["duration"] * 2.0) + 30.0
        deadline = time.time() + timeout_s
        while time.time() < deadline and not final_received:
            msg = ws.recv_message(0.5)
            if not msg:
                continue
            kind, payload = msg
            if kind == "binary":
                handle_binary(payload)
            if kind == "close":
                break

        ws.close()

        if not final_received and not final_text and last_partial:
            final_text = last_partial

        if not final_text:
            raise TimeoutError("timeout waiting for final result")

        emit_final(
            final_text,
            metadata={
                "request_id": args.request_id,
                "duration": info["duration"],
                "segments": len(segments),
            },
        )
        return 0

    except Exception as e:
        emit_error(str(e))
        return 1


if __name__ == "__main__":
    sys.exit(main())
