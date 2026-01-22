#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Doubao SeedASR REST API Bridge for S2T.nvim

新版 REST API 协议（替代原来的 WebSocket 流式协议）
API: POST https://openspeech.bytedance.com/api/v3/auc/bigmodel/submit
"""

import argparse
import base64
import json
import os
import socket
import ssl
import sys
import time
import urllib.parse
import urllib.request
import wave
from datetime import datetime


# 调试日志文件路径 - 固定写入指定目录
REQUEST_ID = None


def timestamp():
    """获取毫秒级时间戳"""
    now = datetime.now()
    return now.strftime("%Y-%m-%d %H:%M:%S") + f".{now.microsecond // 1000:03d}"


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


def read_wav_info(path):
    """读取 WAV 文件信息和 PCM 数据"""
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


def read_file_as_base64(path):
    """读取文件并返回 base64 编码"""
    with open(path, "rb") as f:
        return base64.b64encode(f.read()).decode("utf-8")


def http_post_json(url, headers, body, timeout=30.0):
    """
    发送 HTTP POST JSON 请求
    使用 urllib 避免额外依赖
    """

    # 准备请求数据
    body_json = json.dumps(body, ensure_ascii=False).encode("utf-8")

    # 记录请求头（隐藏敏感信息）
    safe_headers = {}
    for k, v in headers.items():
        if "key" in k.lower() or "token" in k.lower():
            safe_headers[k] = v[:8] + "..." + v[-4:] if len(v) > 12 else "***"
        else:
            safe_headers[k] = v

    # 创建请求
    req = urllib.request.Request(
        url,
        data=body_json,
        headers=headers,
        method="POST"
    )

    try:
        start_time = time.time()

        # 创建 SSL 上下文
        ctx = ssl.create_default_context()

        with urllib.request.urlopen(req, timeout=timeout, context=ctx) as resp:
            status_code = resp.status
            response_headers = dict(resp.headers)
            response_body = resp.read().decode("utf-8")
            elapsed_ms = (time.time() - start_time) * 1000


            # 尝试解析 JSON
            response_json = None
            if response_body == "":
                response_json = {}
            else:
                try:
                    response_json = json.loads(response_body)
                except json.JSONDecodeError:
                    response_json = None

            return {
                "status_code": status_code,
                "headers": response_headers,
                "body": response_body,
                "json": response_json,
                "elapsed_ms": elapsed_ms,
            }

    except urllib.error.HTTPError as e:
        elapsed_ms = (time.time() - start_time) * 1000
        error_body = ""
        try:
            error_body = e.read().decode("utf-8")
        except Exception:
            pass


        # 尝试解析错误响应的 JSON
        error_json = None
        if error_body:
            try:
                error_json = json.loads(error_body)
            except json.JSONDecodeError:
                pass

        return {
            "status_code": e.code,
            "headers": dict(e.headers) if e.headers else {},
            "body": error_body,
            "json": error_json,
            "error": f"{e.code} {e.reason}",
            "elapsed_ms": elapsed_ms,
        }

    except urllib.error.URLError as e:
        elapsed_ms = (time.time() - start_time) * 1000
        return {
            "status_code": 0,
            "error": str(e.reason),
            "elapsed_ms": elapsed_ms,
        }

    except socket.timeout:
        elapsed_ms = (time.time() - start_time) * 1000
        return {
            "status_code": 0,
            "error": "timeout",
            "elapsed_ms": elapsed_ms,
        }


def submit_transcription(url, api_key, resource_id, request_id, audio_base64,
                         audio_info, audio_format="wav", language="auto",
                         enable_itn=True, enable_punc=True):
    """
    提交转录任务到 Doubao SeedASR REST API

    Args:
        url: API 端点
        api_key: API 密钥
        resource_id: 资源 ID (例如 volc.seedasr.auc)
        request_id: 请求跟踪 ID
        audio_base64: Base64 编码的音频数据
        audio_format: 音频格式 (wav, mp3, etc.)
        language: 语言代码 (auto, zh, en, etc.)
        enable_itn: 是否启用反向文本规范化
        enable_punc: 是否启用标点符号

    Returns:
        API 响应
    """
    headers = {
        "Content-Type": "application/json",
        "x-api-key": api_key,
        "X-Api-Resource-Id": resource_id,
        "X-Api-Request-Id": request_id,
        "X-Api-Sequence": "-1",  # -1 表示单次完整请求
    }

    # 构建请求体
    body = {
        "user": {
            "uid": "S2T.nvim",
        },
        "audio": {
            "data": audio_base64,
            "format": audio_format,
            "codec": "raw",
            "rate": audio_info.get("rate"),
            "bits": audio_info.get("width", 2) * 8,
            "channel": audio_info.get("channels"),
        },
        "request": {
            "model_name": "bigmodel",
            "enable_itn": enable_itn,
            "enable_punc": enable_punc,
            "enable_ddc": False,
            "enable_speaker_info": False,
            "enable_channel_split": False,
            "show_utterances": False,
            "vad_segment": False,
            "sensitive_words_filter": "",
        },
    }

    # 如果指定了语言且不是 auto
    if language and language != "auto":
        body["request"]["language"] = language


    return http_post_json(url, headers, body, timeout=60.0)


def query_transcription(url, api_key, resource_id, request_id, x_tt_logid=None):
    headers = {
        "Content-Type": "application/json",
        "x-api-key": api_key,
        "X-Api-Resource-Id": resource_id,
        "X-Api-Request-Id": request_id,
    }
    if x_tt_logid:
        headers["X-Tt-Logid"] = x_tt_logid
    return http_post_json(url, headers, {}, timeout=30.0)


def query_url_from_submit(url):
    if url.endswith("/submit"):
        return url[:-7] + "/query"
    return url.rstrip("/") + "/query"


def get_header_value(headers, key):
    for k, v in headers.items():
        if k.lower() == key.lower():
            return v
    return None


def get_status_code(response):
    headers = response.get("headers") or {}
    code = get_header_value(headers, "X-Api-Status-Code")
    if code:
        return str(code)
    resp_json = response.get("json")
    if isinstance(resp_json, dict):
        header = resp_json.get("header")
        if isinstance(header, dict) and header.get("code") is not None:
            return str(header.get("code"))
    return None


def get_status_message(response):
    headers = response.get("headers") or {}
    msg = get_header_value(headers, "X-Api-Message")
    if msg:
        return msg
    resp_json = response.get("json")
    if isinstance(resp_json, dict):
        header = resp_json.get("header")
        if isinstance(header, dict) and header.get("message"):
            return header.get("message")
    return None


def extract_transcription_result(response):
    """
    从 API 响应中提取转录文本

    Args:
        response: http_post_json 返回的响应对象

    Returns:
        (text, metadata) 元组，如果失败则 text 为 None
    """
    if response.get("error"):
        return None, {"error": response.get("error")}

    status_code = response.get("status_code", 0)
    if status_code != 200:
        error_msg = f"HTTP {status_code}"
        if response.get("json"):
            error_json = response["json"]
            if isinstance(error_json, dict):
                error_msg = error_json.get("message") or error_json.get("error") or error_msg
        return None, {"error": error_msg, "status_code": status_code}

    resp_json = response.get("json")
    if resp_json is None:
        return None, {"error": "invalid JSON response"}


    # 尝试从不同的响应结构中提取文本
    # 结构 1: {"result": {"text": "..."}}
    if isinstance(resp_json.get("result"), dict):
        text = resp_json["result"].get("text")
        if text:
            return text, {"structure": "result.text", "raw": resp_json}

    # 结构 2: {"result": [{"text": "..."}, ...]}
    if isinstance(resp_json.get("result"), list):
        texts = []
        for item in resp_json["result"]:
            if isinstance(item, dict) and item.get("text"):
                texts.append(item["text"])
        if texts:
            return " ".join(texts), {"structure": "result[].text", "raw": resp_json}

    # 结构 3: {"text": "..."}
    if resp_json.get("text"):
        return resp_json["text"], {"structure": "text", "raw": resp_json}

    # 结构 4: {"data": {"text": "..."}}
    if isinstance(resp_json.get("data"), dict):
        text = resp_json["data"].get("text")
        if text:
            return text, {"structure": "data.text", "raw": resp_json}

    # 结构 5: {"data": {"result": {"text": "..."}}}
    if isinstance(resp_json.get("data"), dict) and isinstance(resp_json["data"].get("result"), dict):
        text = resp_json["data"]["result"].get("text")
        if text:
            return text, {"structure": "data.result.text", "raw": resp_json}

    # 结构 6: {"utterances": [{"text": "..."}, ...]}
    if isinstance(resp_json.get("utterances"), list):
        texts = []
        for item in resp_json["utterances"]:
            if isinstance(item, dict) and item.get("text"):
                texts.append(item["text"])
        if texts:
            return " ".join(texts), {"structure": "utterances[].text", "raw": resp_json}

    return None, {"error": "unable to extract text from response", "raw": resp_json}


def main():
    global REQUEST_ID

    parser = argparse.ArgumentParser(description="Doubao SeedASR REST API Bridge")
    parser.add_argument("--url", required=True, help="API endpoint URL")
    parser.add_argument("--resource-id", required=True, help="Resource ID (e.g., volc.seedasr.auc)")
    parser.add_argument("--api-key", required=True, help="API key for authentication")
    # 保留旧参数以兼容，但优先使用 --api-key
    parser.add_argument("--app-key", help="(Deprecated) Use --api-key instead")
    parser.add_argument("--access-key", help="(Deprecated) Use --api-key instead")
    parser.add_argument("--request-id", required=True, help="Request tracking ID")
    parser.add_argument("--wav", required=True, help="Path to WAV audio file")
    parser.add_argument("--query-url", help="Query endpoint URL (default: derive from submit url)")
    parser.add_argument("--timeout", type=float, help="Overall timeout seconds")
    parser.add_argument("--segment-ms", type=int, default=200, help="(Ignored in REST API)")
    parser.add_argument("--language", default="auto", help="Language code (auto, zh, en, etc.)")
    parser.add_argument("--disable-itn", action="store_true", help="Disable inverse text normalization")
    parser.add_argument("--disable-punc", action="store_true", help="Disable punctuation")
    args = parser.parse_args()

    REQUEST_ID = args.request_id
    process_start = time.time()

    # 确定使用哪个 API key
    api_key = args.api_key
    if not api_key:
        # 向后兼容：如果没有 --api-key，尝试使用旧的 --app-key
        api_key = args.app_key

    if not api_key:
        emit_error("Missing API key")
        return 1

    # 记录会话开始

    try:
        # 读取音频文件信息
        wav_start = time.time()

        # 读取 WAV 文件信息
        info = read_wav_info(args.wav)

        # 读取整个文件为 base64
        emit_status("Reading audio file...")
        audio_base64 = read_file_as_base64(args.wav)

        # 提交转录请求
        emit_status("Submitting transcription request...")
        response = submit_transcription(
            url=args.url,
            api_key=api_key,
            resource_id=args.resource_id,
            request_id=args.request_id,
            audio_base64=audio_base64,
            audio_info=info,
            audio_format="wav",
            language=args.language,
            enable_itn=not args.disable_itn,
            enable_punc=not args.disable_punc,
        )
        submit_status = get_status_code(response)
        submit_msg = get_status_message(response)
        x_tt_logid = get_header_value(response.get("headers") or {}, "X-Tt-Logid")


        if submit_status and submit_status != "20000000":
            error_msg = f"submit failed: {submit_status} {submit_msg or ''}".strip()
            emit_error(error_msg)
            return 1

        query_url = args.query_url or query_url_from_submit(args.url)
        timeout_s = args.timeout or max(60.0, info["duration"] * 5.0 + 30.0)
        deadline = time.time() + timeout_s

        emit_status("Querying transcription result...")

        text = None
        metadata = {}
        while time.time() < deadline:
            query_resp = query_transcription(
                query_url,
                api_key,
                args.resource_id,
                args.request_id,
                x_tt_logid=x_tt_logid,
            )
            status_code = get_status_code(query_resp)
            status_msg = get_status_message(query_resp)


            if status_code in ("20000000", "0"):
                text, metadata = extract_transcription_result(query_resp)
                break
            if status_code in ("20000001", "20000002"):
                time.sleep(1.0)
                continue
            if query_resp.get("error"):
                metadata = {"error": query_resp.get("error")}
                break
            if status_code:
                metadata = {"error": f"query failed: {status_code} {status_msg or ''}".strip()}
                break
            time.sleep(1.0)

        if text:
            total_time = time.time() - process_start

            emit_final(
                text,
                metadata={
                    "request_id": args.request_id,
                    "duration": info["duration"],
                    "api_response": metadata,
                },
            )
            return 0

        error_msg = metadata.get("error", "timeout waiting for result")
        emit_error(f"Transcription failed: {error_msg}")
        return 1

    except Exception as e:
        import traceback
        emit_error(str(e))
        return 1


if __name__ == "__main__":
    sys.exit(main())
