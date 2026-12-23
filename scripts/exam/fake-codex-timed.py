#!/usr/bin/env python3
"""假 codex app-server：訊息裡寫 [[秒數:回答]]，過那麼多秒就回那句；收到 turn/interrupt 立刻以 interrupted 結束。
訊息裡寫 [[die:回答]]：等到 <記錄檔>.go 出現就結束程序（結束碼 15），留一個子程序握著輸出；
有寫回答的話，子程序 0.15 秒後才把那一輪的結果寫出來（重現「程序結束了、輸出還沒收完」）。
用法：exec python3 <這個檔> <記錄檔>。不連網、不花額度。dispatch-wait-probe.py 用。"""
import json
import os
import re
import sys
import threading
import time

LOG = sys.argv[1]
THREAD = "timed-thread"
lock = threading.RLock()
state = {"turn": None, "n": 0}


def send(m):
    with lock:
        sys.stdout.write(json.dumps(dict(m, jsonrpc="2.0"), ensure_ascii=False) + "\n")
        sys.stdout.flush()


def note(method, **params):
    send({"method": method, "params": dict(params, threadId=THREAD)})


def end(turn, status, text=None):
    with lock:
        if state["turn"] != turn:
            return
        state["turn"] = None
        if text:
            item = {"id": "m-" + turn, "type": "agentMessage"}
            note("item/started", turnId=turn, item=item)
            note("item/agentMessage/delta", turnId=turn, itemId=item["id"], delta=text)
            note("item/completed", turnId=turn, item=dict(item, text=text))
        with open(LOG, "a", encoding="utf-8") as f:
            f.write("%s %s %s\n" % (turn, status, text or ""))
        note("turn/completed", turn={"id": turn, "status": status})


def die(turn, text):
    while not os.path.exists(LOG + ".go"):
        time.sleep(0.005)
    os.unlink(LOG + ".go")
    with lock:
        if os.fork() == 0:
            time.sleep(0.15)
            if text:
                end(turn, "completed", text)
            time.sleep(0.5)
            os._exit(0)
        with open(LOG, "a", encoding="utf-8") as f:
            f.write("%s died\n" % turn)
        os._exit(15)


for line in sys.stdin:
    try:
        r = json.loads(line)
    except ValueError:
        continue
    method, rid = r.get("method"), r.get("id")
    if method in ("thread/start", "thread/resume"):
        send({"id": rid, "result": {"thread": {"id": THREAD}}})
    elif method == "turn/start":
        with lock:
            state["n"] += 1
            turn = state["turn"] = "t%d" % state["n"]
        dying = re.search(r"\[\[die:([^\]]*)\]\]", json.dumps(r.get("params"), ensure_ascii=False))
        m = re.search(r"\[\[([\d.]+):([^\]]*)\]\]", json.dumps(r.get("params"), ensure_ascii=False))
        send({"id": rid, "result": {"turn": {"id": turn}}})
        note("turn/started", turn={"id": turn})
        if dying:
            threading.Thread(target=die, args=(turn, dying.group(1)), daemon=True).start()
            continue
        t = threading.Timer(float(m.group(1)) if m else 0.3, end, args=(turn, "completed", m.group(2) if m else "好"))
        t.daemon = True
        t.start()
    elif method == "turn/interrupt":
        send({"id": rid, "result": {}})
        end(state["turn"], "interrupted")
    elif rid is not None:
        send({"id": rid, "result": {}})
