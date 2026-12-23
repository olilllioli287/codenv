#!/usr/bin/env python3
"""codenv-todo 的監看紀錄過期判斷不算睡眠（12/22 第二輪審查 6 區第 5 條）。不碰正式檔案。"""
import importlib.machinery
import importlib.util
import pathlib
import subprocess
import sys
import unittest

sys.dont_write_bytecode = True
path = str(pathlib.Path(__file__).resolve().parent / "codenv-todo")
loader = importlib.machinery.SourceFileLoader("codenv_todo", path)
todo = importlib.util.module_from_spec(importlib.util.spec_from_loader("codenv_todo", loader))
loader.exec_module(todo)


class WatchRecords(unittest.TestCase):
    def test_sleep_does_not_expire_a_live_watch(self):
        """掛 30 分鐘的監看，闔蓋 8 小時、醒著 1 分鐘：還沒過期，不能被當成舊的停掉"""
        e = {"expiresAt": 10_000 + 1920, "expiresAwake": 500 + 1920}
        self.assertFalse(todo._watch_expired(e, 10_000 + 28_800, 500 + 60))
        self.assertTrue(todo._watch_expired(e, 10_000 + 28_800, 500 + 1921))

    def test_old_records_still_use_wall_clock(self):
        self.assertTrue(todo._watch_expired({"expiresAt": 100}, 101, 0))
        self.assertFalse(todo._watch_expired({"expiresAt": 100}, 99, 10**9))
        self.assertFalse(todo._watch_expired({}, 10**9, 10**9))

    def test_awake_clock_is_comparable_across_processes(self):
        """不能是 time.monotonic()：蘋果附的 Python 從程序啟動才開始算，另一個程序讀到的會接近 0"""
        other = float(subprocess.run([sys.executable, "-c", "import time; print(time.clock_gettime(time.CLOCK_UPTIME_RAW))"],
                                     capture_output=True, text=True, check=True).stdout)
        self.assertLess(abs(other - todo._awake_seconds()), 5)


if __name__ == "__main__":
    unittest.main(verbosity=2)
