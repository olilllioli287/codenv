#!/usr/bin/env python3
"""看板 agy 執行器：額度判斷看最後結果、做好的答案一定留下、中斷不蓋掉退回原因（12/22 第二輪審查 6 區第 2、8 條）。

用法：scripts/test-agy-run.py [codenv-todo 路徑]。假 agy、假看板、假 HOME，不碰正式檔案、不呼叫模型。
"""
import importlib.machinery
import importlib.util
import json
import os
import pathlib
import signal
import subprocess
import sys
import tempfile
import time
import unittest

sys.dont_write_bytecode = True

TODO = str(pathlib.Path(sys.argv.pop(1) if len(sys.argv) > 1 and not sys.argv[1].startswith("-") and os.path.exists(sys.argv[1])
                        else pathlib.Path(__file__).resolve().parent / "codenv-todo").resolve())
FAKE = '''#!/bin/bash
log=""; while [ $# -gt 0 ]; do [ "$1" = "--log-file" ] && log="$2"; shift; done
echo x >> "%(dir)s/calls"
. "%(dir)s/act"
'''


class AgyRun(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="agy-run-")
        self.dir = pathlib.Path(os.path.realpath(self.tmp.name))
        (self.dir / "home/.local/bin").mkdir(parents=True)
        (self.dir / "w").mkdir()
        (self.dir / "agy").write_text(FAKE % {"dir": self.dir})
        (self.dir / "agy").chmod(0o755)
        self.board = self.dir / "collab.json"

    def tearDown(self):
        self.tmp.cleanup()

    def start(self, act, attempt=1, note=""):
        (self.dir / "act").write_text(act)
        (self.dir / "calls").write_text("")
        step = {"id": "bbbbbb", "text": "審查", "state": "todo", "owner": "gemini4hydrogen", "attempt": attempt, "note": note,
                "cwd": str(self.dir / "w"), "mode": "read"}
        self.board.write_text(json.dumps({"items": [], "goals": [{"id": "aaaaaa", "title": "t", "status": "active", "by": "x", "steps": [step]}]}))
        env = {k: v for k, v in os.environ.items() if not k.startswith("CODENV_")}
        env.update(HOME=str(self.dir / "home"), CODENV_COLLAB_FILE=str(self.board), CODENV_AGY=str(self.dir / "agy"),
                   CODENV_AGY_PET_SAY="/usr/bin/true", CODENV_AGY_IDLE="4", CODENV_AGY_RETRY="2")
        return subprocess.Popen([sys.executable, TODO, "agy-run"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def step(self):
        return json.loads(self.board.read_text())["goals"][0]["steps"][0]

    def calls(self):
        return len((self.dir / "calls").read_text().split())

    def result(self):
        p = self.step().get("result")
        return pathlib.Path(p).read_text() if p else ""

    def wait_for(self, fn, seconds=60):
        end = time.monotonic() + seconds
        while time.monotonic() < end and not fn():
            time.sleep(0.2)
        return fn()

    def run_until_idle(self, act, **kw):
        p = self.start(act, **kw)
        try:
            p.wait(90)
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()

    def test_finished_answer_survives_transient_429(self):
        """中途 429、自己重試成功、只是漏寫 HANDOFF：做一次就完成，答案留著，不暫停別的步驟"""
        self.run_until_idle('echo "I1222 retrying after transient 429 from server, attempt 1 ok" >> "$log"\necho "完整的審查結果，共三條。"\n')
        self.assertEqual((self.calls(), self.step()["state"]), (1, "done"), self.step().get("note"))
        self.assertIn("完整的審查結果", self.result())
        self.assertFalse(list(self.dir.rglob("pause.json")))

    def test_real_quota_failure_still_pauses_and_keeps_partial(self):
        p = self.start('echo "做到一半的內容"\necho "RESOURCE_EXHAUSTED: quota exceeded, retry after 600s" >> "$log"\nexit 1\n')
        try:
            self.assertTrue(self.wait_for(lambda: list(self.dir.rglob("pause.json"))), "真的用完要暫停")
            self.assertTrue(self.wait_for(lambda: self.step()["state"] == "todo"))
            self.assertEqual(self.calls(), 1)
            self.assertIn("做到一半的內容", self.result())
        finally:
            p.terminate()
            p.wait(20)

    def assert_quota_pause(self, act):
        p = self.start(act)
        try:
            self.assertTrue(self.wait_for(lambda: list(self.dir.rglob("pause.json")), 15), self.step())
            self.assertTrue(self.wait_for(lambda: self.step()["state"] == "todo"))
            self.assertEqual(self.calls(), 1)
        finally:
            p.terminate()
            p.wait(20)

    def assert_unsure(self, act, keeps):
        """不重做、不算完成、不暫停別的步驟，內容留著"""
        self.run_until_idle(act)
        self.assertEqual((self.calls(), self.step()["state"]), (1, "blocked"), self.step().get("note"))
        self.assertIn("不確定", self.step()["note"])
        self.assertIn(keeps, self.result())
        self.assertFalse(list(self.dir.rglob("pause.json")))

    def test_quota_error_with_exit_zero_is_not_an_answer(self):
        """印出來的整段 agy 也寫進 stderr：是錯誤，不看開頭是什麼字"""
        for text in ("Error: RESOURCE_EXHAUSTED quota exceeded, retry after 600s", "HTTP 429 Too Many Requests", "[agy] HTTP/2 429: rate limited"):
            with self.subTest(text):
                self.tearDown(); self.setUp()
                self.assert_quota_pause('echo "%s"\necho "%s" >&2\n' % (text, text))

    def test_quota_error_followed_by_long_closing_is_never_done(self):
        """錯誤後面還有 60 行收尾"""
        tail = 'for i in $(seq 60); do echo "shutdown $i" >> "$log"; done\n'
        self.assert_quota_pause('echo "HTTP 429 Too Many Requests"\necho "HTTP 429 Too Many Requests" >&2\n' + tail)
        self.tearDown(); self.setUp()
        self.assert_quota_pause('echo "HTTP 429 Too Many Requests" >&2\n' + tail + 'exit 1\n')
        self.tearDown(); self.setUp()
        self.assert_unsure('echo "HTTP 429 Too Many Requests"\necho "HTTP 429 Too Many Requests" >> "$log"\n' + tail, "HTTP 429")
        self.tearDown(); self.setUp()
        self.assert_unsure('echo "做到一半"\necho "HTTP 429 Too Many Requests" >> "$log"\n' + tail + 'exit 1\n', "做到一半")

    def test_short_answer_about_429_is_done(self):
        """正常短回答提到 429（開頭就是也一樣）：agy 自己沒出過額度錯誤，或照格式寫了 HANDOFF，就是完成"""
        retry = 'echo "transient 429, retry ok" >> "$log"\n'
        for before, text, after in (("", "429 是這段程式需要處理的錯誤。", ""), ("", "quota exceeded 這個分支沒有測試。", ""),
                                    (retry, "429 是這段程式需要處理的錯誤。", 'echo "HANDOFF: done"\n')):
            with self.subTest(text + after):
                self.tearDown(); self.setUp()
                self.run_until_idle(before + 'echo "%s"\n' % text + after)
                self.assertEqual((self.calls(), self.step()["state"]), (1, "done"), self.step().get("note"))
                self.assertIn(text, self.result())

    def test_answer_that_could_be_an_error_goes_to_a_person(self):
        """回答提到 429、沒寫 HANDOFF、agy 也記了 429：分不清，不重做也不算完成"""
        self.assert_unsure('echo "transient 429, retry ok" >> "$log"\necho "429 是這段程式需要處理的錯誤。"\n', "需要處理的錯誤")
        self.tearDown(); self.setUp()
        self.assert_unsure('echo "審查到一半的內容"\necho "HTTP 429 Too Many Requests" >&2\n', "審查到一半")

    def test_error_only_on_stdout_is_never_done(self):
        """結束碼 0、只有 stdout 印出額度錯誤、別處都沒記：不能當成做完"""
        for text in ("HTTP 429 Too Many Requests", "Error: RESOURCE_EXHAUSTED\nRequest ID: abc", "審查到一半的內容寫在這裡\nHTTP 429 Too Many Requests", "額度已用完，請三小時後再試",
                     "HTTP 429 Too Many Requests，請稍後再試"):
            with self.subTest(text):
                self.tearDown(); self.setUp()
                self.assert_unsure("cat <<'X'\n%s\nX\n" % text, text.split("\n")[-1])

    def test_mixed_language_error_line_is_told_from_an_answer(self):
        """同一行又有英文錯誤又有中文：錯誤不能算完成；只是在講 429 的回答照樣算完成"""
        os.environ["CODENV_COLLAB_FILE"] = str(self.board)
        loader = importlib.machinery.SourceFileLoader("todo_under_test", TODO)
        m = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
        loader.exec_module(m)
        errors = ["HTTP 429 Too Many Requests，請稍後再試", "HTTP 429：請求過於頻繁，請稍候重試", "錯誤：429 Too Many Requests，請稍後再試一次",
                  "請求失敗：HTTP 429 Too Many Requests", "Error: RESOURCE_EXHAUSTED（你已超過目前的使用上限）", "quota exceeded，請 3 小時後再試",
                  "429 請稍後再試", "rate limit reached, 請稍後重試", "額度已用完，請三小時後再試",
                  "HTTP 429 Too Many Requests\n請稍後再試一次", "正在讀檔案\nHTTP 429：請求過多，請 30 秒後重試"]
        answers = ["429 是這段程式需要處理的錯誤。", "quota exceeded 這個分支沒有測試。", "這段程式沒有處理 429，建議加上重試。", "429：這段程式沒有處理，會直接當掉",
                   "遇到 HTTP 429 時程式會直接結束，沒有重試", "錯誤：429 這個情況沒有處理", "HTTP 429 的處理寫在第 30 行，沒有問題",
                   "收到 429 後請稍後再試的邏輯沒有實作", "rate limit：這個函式沒有考慮到", "Error 訊息裡的 429 沒有翻譯成中文",
                   # 錯誤的格式、錯誤的用詞都有，但還說了別的
                   "HTTP 429：這個分支已補上測試。", "429 請稍後再試的提示已修", "HTTP 429 Too Many Requests：已補測試", "HTTP 429：請求過於頻繁的提示已修",
                   "Error: RESOURCE_EXHAUSTED（這個分支已補上處理）", "quota exceeded，請稍後再試的文字已改好", "429 這段已改成稍後重試", "HTTP 429 已修好",
                   "額度已用完的提示已修好", "用量用完時的處理已補上測試。", "請求失敗：HTTP 429 的處理已補上"]
        for want, texts in (("unsure", errors), ("done", answers)):
            for text in texts:
                with self.subTest(text):
                    self.assertEqual(m.agy_outcome(0, text, "", "")[0], want)

    def test_login_failures_share_the_limit_with_quota(self):
        """每次都登入失效（stderr 同時有 429，或跟額度輪流）：最多重做 3 次就停"""
        login = 'echo "silent auth failed" >> "$log"\n'
        for act in (login + "exit 1\n", login + 'echo "HTTP 429 Too Many Requests" >&2\nexit 1\n',
                    'if [ $(( $(wc -l < "$(dirname "$0")/calls") %% 2 )) = 0 ]; then echo "HTTP 429 Too Many Requests" >&2; else %s fi\nexit 1\n' % login):
            with self.subTest(act):
                self.tearDown(); self.setUp()
                p = self.start(act.replace("%%", "%"))
                try:
                    def step():        # 不等 30 分鐘：暫停檔一出現就拿掉
                        for f in self.dir.rglob("pause.json"):
                            if self.step()["state"] != "doing":
                                f.unlink()
                        return self.calls() >= 6 or self.step()["state"] == "blocked"
                    self.assertTrue(self.wait_for(step, 80), self.step())
                    self.assertEqual((self.calls(), self.step()["state"]), (4, "blocked"), self.step().get("note"))
                finally:
                    p.terminate()
                    p.wait(20)

    def test_unrelated_failure_with_answer_about_429(self):
        """中途 429 重試成功，最後死在別的原因：不能當成額度用完自動重做"""
        self.assert_unsure('echo "transient 429, retry ok" >> "$log"\necho "429 要處理"\necho "找不到檔案" >&2\nexit 3\n', "429 要處理")
        self.assertIn("找不到檔案", self.step()["note"])

    def test_quota_pause_keeps_rejection_reason(self):
        p = self.start('echo "RESOURCE_EXHAUSTED: quota exceeded, retry after 600s" >> "$log"\nexit 1\n', attempt=2, note="沒有附行號")
        try:
            self.assertTrue(self.wait_for(lambda: list(self.dir.rglob("pause.json"))))
            self.assertTrue(self.wait_for(lambda: self.step()["state"] == "todo"))
            self.assertEqual(self.step()["note"], "沒有附行號")
        finally:
            p.terminate()
            p.wait(20)

    def test_other_failure_after_early_429_is_not_quota(self):
        self.run_until_idle('echo "transient 429, retry ok" >> "$log"\nfor i in $(seq 60); do echo "step $i" >> "$log"; done\necho "找不到檔案" >&2\nexit 3\n')
        self.assertEqual((self.calls(), self.step()["state"]), (1, "blocked"))
        self.assertIn("結束碼 3", self.step()["note"])

    def interrupted_note(self, **kw):
        p = self.start("sleep 60\n", **kw)
        try:
            self.assertTrue(self.wait_for(lambda: self.calls() == 1 and self.step().get("agyPid")))
            p.send_signal(signal.SIGTERM)
            p.wait(30)
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()
        self.assertEqual(self.step()["state"], "todo")
        return self.step()["note"]

    def test_interrupt_keeps_rejection_reason(self):
        self.assertEqual(self.interrupted_note(attempt=2, note="沒有附行號"), "沒有附行號")

    def test_interrupt_on_first_attempt_says_why(self):
        self.assertIn("執行器結束", self.interrupted_note())


if __name__ == "__main__":
    unittest.main(verbosity=2)
