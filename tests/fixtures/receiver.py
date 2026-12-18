"""An isolated JSON-lines receiver. Only in-memory test data, no terminal IO."""
import json
import sys
import threading

lock = threading.Lock()
sessions = {
    key: dict(title="same", session=key, state="idle", draft="", events=[])
    for key in ("a", "b")
}


def emit(reply):
    line = json.dumps(reply, ensure_ascii=False)
    with lock:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()


def emit_later(reply, delay_ms):
    timer = threading.Timer(delay_ms / 1000.0, emit, args=(reply,))
    timer.daemon = True
    timer.start()


def with_meta(reply, request):
    if "request_id" in request:
        reply["request_id"] = request["request_id"]
        reply["target_version"] = request.get("target_version")
        reply["action"] = request.get("action")
    return reply


def handle(request):
    target = sessions[request["surface"]]
    action = request["action"]
    if action == "inspect":
        reply = dict(target)
        if "_probe_id" in request:
            reply["_probe_id"] = request["_probe_id"]
        return reply, 0
    if action == "change":
        # Inject a change between the caller's inspection and delivery.
        for field in ("session", "state", "draft"):
            if field in request:
                target[field] = request[field]
        if "_probe_id" in request:
            return {"changed": True, "_probe_id": request["_probe_id"]}, 0
        return None, 0
    if action not in ("fill", "submit"):
        raise ValueError("unsupported action")
    if (target["session"] != request.get("session")
            or target["state"] != "idle" or target["draft"]):
        return with_meta({"receipt": "rejected", "status": "rejected",
                          "code": request.get("reject_code", "rejected")}, request), 0
    text = request["text"]
    target["events"].append([action, text.encode("utf-8").hex()])
    if action == "fill":
        target["draft"] = text
    reply = with_meta({"receipt": action, "status": "ok"}, request)
    fault = request.get("fault")
    if fault == "drop_receipt":
        return None, 0
    if fault == "delay_receipt":
        return reply, int(request.get("delay_ms", 250))
    if fault == "reject":
        return with_meta({"receipt": "rejected", "status": "rejected",
                          "code": request.get("reject_code", "rejected")}, request), 0
    return reply, 0


for line in sys.stdin:
    request = json.loads(line)
    reply, delay_ms = handle(request)
    if reply is None:
        continue
    if delay_ms > 0:
        emit_later(reply, delay_ms)
    else:
        emit(reply)
