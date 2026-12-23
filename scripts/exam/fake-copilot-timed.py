#!/usr/bin/env python3
"""假 copilot --acp：訊息裡寫 [[秒數:回答]] 過那麼多秒回那句；寫 [[ask]] 就要求跑一個指令，等 codenv 回覆才結束。
用法：exec python3 <這個檔> <記錄檔>。不連網、不花額度。dispatch-wait-probe.py 用。"""
import json
import re
import sys
import threading

lock = threading.RLock()


def log(text):
    with lock, open(sys.argv[1], "a", encoding="utf-8") as f:
        f.write(text + "\n")


def send(m):
    with lock:
        sys.stdout.write(json.dumps(dict(m, jsonrpc="2.0"), ensure_ascii=False) + "\n")
        sys.stdout.flush()


def end(rid, text):
    send({"method": "session/update", "params": {"sessionId": "S", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}})
    log("done " + text)
    send({"id": rid, "result": {"stopReason": "end_turn"}})


prompt = None
for line in sys.stdin:
    try:
        r = json.loads(line)
    except ValueError:
        continue
    method, rid = r.get("method"), r.get("id")
    if method is None and rid == 900:
        log("answer " + json.dumps(r.get("result")))
        end(prompt, "核准卡已回覆")
    elif method == "session/prompt":
        text = json.dumps(r.get("params"), ensure_ascii=False)
        if "[[ask]]" in text:
            prompt = rid
            log("asking")
            send({"id": 900, "method": "session/request_permission", "params": {
                "sessionId": "S", "toolCall": {"toolCallId": "T", "kind": "execute", "title": "touch x", "rawInput": {"command": "touch x"}},
                "options": [{"optionId": "yes", "kind": "allow_once"}, {"optionId": "no", "kind": "reject_once"}]}})
            continue
        m = re.search(r"\[\[([\d.]+):([^\]]*)\]\]", text)
        t = threading.Timer(float(m.group(1)) if m else 0.3, end, args=(rid, m.group(2) if m else "好"))
        t.daemon = True
        t.start()
    elif rid is not None:
        send({"id": rid, "result": {"sessionId": "S"} if (method or "").startswith("session/") else {}})
