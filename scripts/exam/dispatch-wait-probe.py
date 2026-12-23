#!/usr/bin/env python3
"""12/22 第二輪審查 6 區第 3、4、6 條的整條路重現：隔離實例＋假 Claude 總指揮＋假 Codex 施工格，用真的 codenv-todo 派工。

用法：dispatch-wait-probe.py <Workbench 執行檔> <暫存資料夾> [stop|timeout|killed|queued|partial|order|ending|approval …]（沒寫＝全部）
不花額度（假 CLI）、不碰正式資料（--state-dir）、主視窗藏起來不搶焦點。
"""
import importlib.util
import json
import os
import pathlib
import socket
import subprocess
import sys
import tempfile
import time
import uuid

HERE = pathlib.Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("rc0702", HERE / "rc0702-commander-probe.py")
rc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rc)
STOPPED = "〔施工停止通知"


class Env(rc.Env):
    def __init__(self, binary, root, name):
        super().__init__(root, root, name)
        self.bin = str(pathlib.Path(binary).resolve())
        self.codex_wrapper.write_text("#!/bin/sh\nexec python3 %s %s\n" % (HERE / "fake-codex-timed.py", self.codex_log))
        self.copilot_log = self.dir / "copilot.log"
        self.copilot_log.write_text("")
        self.copilot_wrapper = self.dir / "fake-copilot"
        self.copilot_wrapper.write_text("#!/bin/sh\nexec python3 %s %s\n" % (HERE / "fake-copilot-timed.py", self.copilot_log))
        self.copilot_wrapper.chmod(0o755)
        self.proc = None

    def start(self, again=False):
        """again＝同一份資料重開，不再新增總指揮"""
        env = {k: v for k, v in os.environ.items() if not k.startswith("CODENV_")}
        env["CODENV_COMPACT_DIR"] = str(self.state / "compact-state")
        env["CODENV_POOL_USAGE_FILE"] = str(self.state / "pool-usage.json")
        self.proc = subprocess.Popen(
            [self.bin, "--state-dir", str(self.state), "--background", "--test-hidden", "-NSAppSleepDisabled", "YES",
             "-ApplePersistenceIgnoreState", "YES", "--claude-home", str(self.state / ".claude"), "--usage-fake",
             "--agy-bin", str(rc.FAKE_AGY), "--chat-claude", str(self.wrapper), "--codex-bin", str(self.codex_wrapper),
             "--copilot-bin", str(self.copilot_wrapper),
             *([] if again else ["--commander-op", "0.5:new:ExamChief:ExamGroup:%s:single" % self.proj]), "--dump-commanders", "3:%s" % (self.dir / "cmd.json"),
             # 只有 stop 用得到；這兩個動作舊版執行檔不認得
             *(["--store-op", "20:pressstop:1:0", "--store-op", "27:usersay:1:1"] if self.dir.name == "stop" else [])],
            env=env, stdin=subprocess.DEVNULL, stdout=open(self.dir / "app.log", "w"), stderr=subprocess.STDOUT)

        for f in (self.dir / "cmd.json", self.state / "browser" / "socket"):
            f.unlink(missing_ok=True)

        def ready():
            try:
                ids = [s.get("chiefID") for s in json.loads((self.dir / "cmd.json").read_text()).get("sessions", []) if s.get("chiefID")]
            except (OSError, ValueError):
                return None
            return ids[0] if ids and (self.state / "browser" / "socket").exists() else None
        self.chief_id = self.wait_until(ready, 40) or ""
        return bool(self.chief_id)

    def stop(self):
        self.proc.terminate()
        try:
            self.proc.wait(8)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()

    def worker(self):
        engine = ["--engine", "copilot"] if self.dir.name == "approval" else ["--engine", "codex", "--model", "gpt-6-luna"]
        code, out = self.todo("new", "C1", *engine, "--dir", str(self.proj))
        return rc.check("建出施工格", code == 0, out.strip())

    def raw(self, text, wait=False, timeout=20):
        """跟 codenv-todo 走同一個 app_call，但拿 App 的原始回覆"""
        code = ("import importlib.machinery as m, importlib.util as u, json, sys; l = m.SourceFileLoader('todo', sys.argv[1]); "
                "t = u.module_from_spec(u.spec_from_loader('todo', l)); l.exec_module(t); print(json.dumps(t.app_call(json.loads(sys.argv[2]), 'send', timeout=60)))")
        env = dict(os.environ, CODENV_BROWSER_DIR=str(self.state / "browser"), CODENV_STATE_DIR=str(self.state), PYTHONDONTWRITEBYTECODE="1")
        req = {"cmd": "send", "conv": self.chief_id, "target": "C1", "text": text, "wait": wait, "timeout": timeout, "interrupt": False, "steer": False, "watchMode": "off"}
        r = subprocess.run([sys.executable, "-c", code, str(rc.TODO), json.dumps(req)], env=env, capture_output=True, text=True, timeout=90, check=False)
        try:
            return json.loads(r.stdout.splitlines()[-1])
        except (ValueError, IndexError):
            return {"error": (r.stdout + r.stderr)[-200:]}

    def send(self, text, *more, background=False):
        args = ["send", "C1", text, *more]
        if not background:
            return self.todo(*args)
        env = dict(os.environ, CODENV_BROWSER_DIR=str(self.state / "browser"), CODENV_STATE_DIR=str(self.state), CODENV_CONVERSATION=self.chief_id)
        return subprocess.Popen([sys.executable, str(rc.TODO), *args], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)

    def call(self, **req):
        """直接走 socket（跟 codenv-todo 同一個入口），省掉開 python 的時間：要趕在 0.3 秒內"""
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(40)
        folder = self.state / "browser"         # socket 這個檔裡寫的是真正的 socket 路徑
        s.connect((folder / "socket").read_text().strip())
        req.update(conv=self.chief_id, target="C1", token=(folder / "token").read_text().strip())
        if req["cmd"] == "send":
            req = dict({"wait": False, "interrupt": False, "steer": False, "timeout": 30, "dispatchID": str(uuid.uuid4()), "watchMode": "off"}, **req)
        s.sendall((json.dumps(req, ensure_ascii=False) + "\n").encode())
        data = b""
        while chunk := s.recv(1 << 16):
            data += chunk
        s.close()
        return json.loads(data)

    def die(self):
        """讓施工格的程序現在結束，回來時還在收最後的輸出"""
        n = self.codex_log.read_text().count(" died")
        pathlib.Path(str(self.codex_log) + ".go").touch()
        self.wait_until(lambda: self.codex_log.read_text().count(" died") > n, 10, 0.003)
        time.sleep(0.03)

    def ledger(self):
        time.sleep(0.5)
        convs = json.loads((self.state / "state.json").read_text())["conversations"]
        return ["#%s=%s" % (d["sequence"], d.get("state")) for c in convs if c["title"] == "C1" for d in c.get("commanderDispatches") or []]

    def done(self, answer, seconds=30):
        return self.wait_until(lambda: answer in self.codex_log.read_text(), seconds)

    def got(self, kind, text="", seconds=8):
        return self.wait_until(lambda: [l for l in self.notices(kind) if text in l], seconds)


def case_stop(e):
    """使用者在那格按停止（走輸入框同一個入口），之後自己問別的"""
    e.send("[[40:長工作]]", "--no-watch")
    e.wait_until(lambda: "interrupted" in e.codex_log.read_text(), 25)
    rc.check("停止後帳本收尾", e.ledger() == ["#1=cancelled"], str(e.ledger()))
    rc.check("派工者收到一則停止通知", len(e.got(STOPPED)) == 1, "%d 則" % len(e.notices(STOPPED)))
    e.done("天氣很好")
    time.sleep(3)
    rc.check("之後的對話不觸發完成通知", not e.notices(), "%d 則" % len(e.notices()))
    rc.check("停止通知仍只有一則", len(e.notices(STOPPED)) == 1)


def case_timeout(e):
    code, out = e.send("[[8:慢工作做完]]", "--wait", "--timeout", "3", "--no-watch")
    rc.check("--wait 逾時有回報", code != 0 and "逾時" in out, out.strip()[:120])
    e.done("慢工作做完")
    rc.check("逾時後做完，派工者收到完成通知", len(e.got(rc.NOTICE, "慢工作做完")) == 1)


def case_killed(e):
    p = e.send("[[6:斷線後做完]]", "--wait", "--timeout", "60", "--no-watch", background=True)
    time.sleep(2)
    p.kill()
    p.wait()
    e.done("斷線後做完")
    rc.check("呼叫端被中斷，做完仍通知一次", len(e.got(rc.NOTICE, "斷線後做完")) == 1)


def case_queued(e):
    e.send("[[14:前一件]]", "--no-watch")
    t = time.monotonic()
    code, out = e.send("[[1:排隊的這件]]", "--wait", "--timeout", "3", "--no-watch")
    took = time.monotonic() - t
    rc.check("還在排隊時，在客戶端斷線（13 秒）前就回報", code != 0 and "還在排隊" in out and took < 12, "%.1f 秒 %s" % (took, out.strip()[:120]))
    e.done("排隊的這件")
    rc.check("輪到它做完後有通知", bool(e.got(rc.NOTICE, "排隊的這件")))


def case_partial(e):
    """排隊時前一則寫完了、自己這則還沒寫就逾時：不能把前一則的答案當成自己做到一半的內容"""
    e.send("[[3:前一則的答案]]", "--no-watch")
    code, out = e.send("[[30:還沒寫]]", "--wait", "--timeout", "4", "--no-watch")
    rc.check("逾時回報裡沒有別則的答案", code != 0 and "前一則的答案" not in out, out.strip()[:120])


def case_order(e):
    wrong = []
    for i in range(6):
        e.send("[[2:甲%d]]" % i, "--no-watch")
        p = e.send("[[1.3:乙%d]]" % i, "--wait", "--timeout", "30", "--no-watch", background=True)
        time.sleep(0.8)
        e.send("[[2:丙%d]]" % i, "--no-watch")
        out = p.communicate(timeout=60)[0]
        if "乙%d" % i not in out or "丙%d" % i in out or "甲%d" % i in out:
            wrong.append(out.strip().replace("\n", " ")[-60:])
        e.done("丙%d" % i)
    rc.check("前後都有別則時，拿到的一定是自己那則的回答（6 次）", not wrong, str(wrong))


def case_ending(e):
    """程序剛結束、最後的輸出還在收：停止後馬上再派、或 send --interrupt（一般、--wait）。
    前一件：結果有寫出來就是完成，沒有就是停止；自己停的不通知自己；新的那件照常做完"""
    n = 0
    for answer in ("", "前一件做完了"):
        for how in ("stop 後馬上 send", "send --interrupt", "send --interrupt --wait"):
            name = "%s（前一件%s）" % (how, "有結果" if answer else "沒有結果")
            old, new = n + 1, n + 2
            n += 2
            stops, dones = len(e.notices(STOPPED)), len(e.notices())
            e.send("[[die:%s]]" % (answer and "%s%d" % (answer, old)), "--no-watch")
            rc.check(name + "：前一件在做", bool(e.wait_until(lambda: "#%d=running" % old in e.ledger(), 15)))
            e.die()
            text = "[[0.5:新的%d]]" % new
            if how.startswith("stop"):
                first = e.call(cmd="stop")
                r = e.call(cmd="send", text=text)
                rc.check(name + "：停得下來", first.get("ok") is True, str(first))
            else:
                r = e.call(cmd="send", text=text, interrupt=True, wait="--wait" in how)
            rc.check(name + "：新的那件送出", r.get("ok") is True and ("--wait" not in how or "新的%d" % new in (r.get("reply") or "")), str(r)[:200])
            e.done("新的%d" % new)
            time.sleep(1.5)
            want = ["#%d=%s" % (old, "completed" if answer else "cancelled"), "#%d=completed" % new]
            rc.check(name + "：帳本", e.ledger()[-2:] == want, "%s 要 %s" % (e.ledger()[-2:], want))
            rc.check(name + "：自己停的不通知自己", len(e.notices(STOPPED)) == stops, "多 %d 則" % (len(e.notices(STOPPED)) - stops))
            expected = (1 if answer else 0) + (0 if "--wait" in how else 1)
            rc.check(name + "：完成通知", len(e.notices()) - dones == expected, "%d 則，要 %d" % (len(e.notices()) - dones, expected))


def case_approval(e):
    """沒選過模式的 Copilot（12/22 起先問再做）：閒置、排隊、--wait、續跑的回覆都要帶權限模式，派工的人看得到「會等核准」"""
    note = "等使用者按了才繼續"
    path = e.state / "state.json"
    c1 = lambda: next((c for c in json.loads(path.read_text())["conversations"] if c["title"] == "C1"), None)
    if not rc.check("施工格已寫進存檔", e.wait_until(c1, 10)):      # 存檔是延後寫的，太早結束 App 這格還沒落地
        return
    e.stop()
    data = json.loads(path.read_text())
    for c in data["conversations"]:
        if c["title"] == "C1":
            c.pop("permissionMode", None)
    path.write_text(json.dumps(data, ensure_ascii=False))
    if not rc.check("拿掉存檔的模式後重開", e.start(again=True)):
        return
    log = lambda text, sec=20: e.wait_until(lambda: text in e.copilot_log.read_text(), sec)
    code, out = e.send("[[4:第一件]]", "--no-watch")
    rc.check("閒置時送：印提醒", code == 0 and note in out, out.strip()[-120:])
    r = e.raw("[[1:第二件]]")
    rc.check("排隊時送：回覆帶 default", r.get("queued") is True and r.get("permissionMode") == "default", str(r)[:200])
    log("done 第二件")
    r = e.raw("[[1:閒置再送]]")
    rc.check("閒置時送：回覆帶 default", r.get("ok") is True and not r.get("queued") and r.get("permissionMode") == "default", str(r)[:200])
    log("done 閒置再送")
    r = e.raw("[[1:等到回答]]", wait=True)
    rc.check("--wait 拿到回答：帶 default", "等到回答" in str(r.get("reply")) and r.get("permissionMode") == "default", str(r)[:200])
    r = e.raw("[[ask]]", wait=True)
    rc.check("--wait 遇到核准：立刻回報在等，帶 default", r.get("waiting") is True and r.get("permissionMode") == "default", str(r)[:200])
    rc.check("Copilot 真的停著等，沒有自己放行", log("asking", 5) and "answer" not in e.copilot_log.read_text())
    # 做到一半的不能續跑；前一件還停在核准時再排一件，砍掉後它是「不確定有沒有送到」，加 --force-uncertain 才能續跑
    later = e.raw("[[1:還沒送出]]").get("messageID")
    rc.check("排著的那件已寫進存檔", bool(later) and e.wait_until(lambda: any(d["messageID"] == later and d.get("state") in ("queued", "sending") for d in c1().get("commanderDispatches") or []), 10), str(later))
    e.proc.kill()
    e.proc.wait()
    # 紀錄檔 3 分鐘內被寫過會當成「別處還在用」而不送（既有保護）：測試資料的時間往前調，不真的等
    log_file = pathlib.Path(tempfile.gettempdir()) / "codenv-test-copilot" / (c1()["claudeSession"].lower() + ".jsonl")
    os.utime(log_file, (time.time() - 600,) * 2)
    if not rc.check("做到一半被砍掉後重開", e.start(again=True)):
        return
    code, out = e.todo("dispatch", "resume", str(later), "--force-uncertain")
    rc.check("續跑：送出去而且印提醒", code == 0 and note in out and log("done 還沒送出"), out.strip()[-200:])
    rc.check("整輪下來存檔都沒有被寫進模式", c1() is not None and c1().get("permissionMode") is None, str((c1() or {}).get("permissionMode")))


if __name__ == "__main__":
    binary, root = sys.argv[1], sys.argv[2]
    for name in sys.argv[3:] or ["stop", "timeout", "killed", "queued", "partial", "order", "ending"]:
        print("== %s" % name, flush=True)
        env = Env(binary, root, name)
        try:
            if rc.check("隔離實例啟動", env.start()) and env.worker():
                globals()["case_" + name](env)
        finally:
            env.stop()
    sys.exit(1 if rc.FAILED else 0)
