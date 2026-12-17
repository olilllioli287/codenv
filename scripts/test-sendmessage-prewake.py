#!/usr/bin/env python3
"""scripts/sendmessage-prewake.py 的單元測試（使用假 codenv-todo 與暫存狀態目錄）。"""
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest


HERE = os.path.dirname(os.path.realpath(__file__))
HOOK = os.path.join(HERE, "sendmessage-prewake.py")


class SendMessagePrewakeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="sm-prewake-")
        self.state_dir = os.path.join(self.tmp, "state")
        self.bin_dir = os.path.join(self.tmp, "bin")
        os.makedirs(self.bin_dir, exist_ok=True)
        self.log_file = os.path.join(self.tmp, "calls.jsonl")

        self.ok_bin = self._make_fake_bin(
            "todo-ok",
            """#!/usr/bin/env python3
import json, os, sys
rec = {
    "argv": sys.argv[1:],
    "env": {k: os.environ.get(k) for k in ("CODENV_BROWSER_DIR", "CODENV_CONVERSATION", "CODENV_STATE_DIR", "CODENV_SCOPED_TOKEN", "CODENV_SOCKET")},
}
with open(os.environ["FAKE_LOG"], "a", encoding="utf-8") as f:
    f.write(json.dumps(rec, ensure_ascii=False) + "\\n")
sys.stdout.write("已喚醒\\n")
sys.exit(0)
""",
        )
        self.dup_bin = self._make_fake_bin(
            "todo-dup",
            """#!/usr/bin/env python3
import json, os, sys
rec = {"argv": sys.argv[1:]}
with open(os.environ["FAKE_LOG"], "a", encoding="utf-8") as f:
    f.write(json.dumps(rec, ensure_ascii=False) + "\\n")
sys.stderr.write("喚醒失敗：有 2 個未封存聊天室都叫「同名」\\n")
sys.exit(1)
""",
        )
        self.slow_bin = self._make_fake_bin(
            "todo-slow",
            """#!/usr/bin/env python3
import sys, time
time.sleep(30)
sys.exit(0)
""",
        )

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _make_fake_bin(self, name, body):
        path = os.path.join(self.bin_dir, name)
        with open(path, "w", encoding="utf-8") as f:
            f.write(body)
        os.chmod(path, 0o755)
        return path

    def _clear_log(self):
        if os.path.exists(self.log_file):
            os.unlink(self.log_file)

    def _read_calls(self):
        if not os.path.exists(self.log_file):
            return []
        with open(self.log_file, "r", encoding="utf-8") as f:
            return [json.loads(line) for line in f if line.strip()]

    def _run_hook(self, payload, todo_bin=None, extra_env=None):
        env = dict(os.environ)
        env["SENDMESSAGE_PREWAKE_STATE"] = self.state_dir
        env["FAKE_LOG"] = self.log_file
        if todo_bin is not None:
            env["CODENV_TODO_BIN"] = todo_bin
        if extra_env:
            env.update(extra_env)
        stdin_text = payload if isinstance(payload, str) else json.dumps(payload, ensure_ascii=False)
        proc = subprocess.run(
            [sys.executable, HOOK],
            input=stdin_text,
            capture_output=True,
            text=True,
            env=env,
            timeout=15,
        )
        self.assertEqual(proc.returncode, 0, msg=f"hook must always exit 0, stderr={proc.stderr!r}")
        self.assertEqual(proc.stdout, "", msg=f"hook stdout must always be empty, got={proc.stdout!r}")
        return proc

    def test_named_target_calls_touch(self):
        self._run_hook(
            {"tool_name": "SendMessage", "tool_input": {"to": "副把手", "message": "hi", "summary": "s"}},
            todo_bin=self.ok_bin,
        )
        calls = self._read_calls()
        self.assertEqual([c["argv"] for c in calls], [["touch", "副把手"]])

    def test_strips_trailing_ref(self):
        self._run_hook(
            {"tool_name": "SendMessage", "tool_input": {"to": "副把手 [ref]", "message": "hi"}},
            todo_bin=self.ok_bin,
            extra_env={"SENDMESSAGE_PREWAKE_NOW": "1000"},
        )
        self._run_hook(
            {"tool_name": "SendMessage", "tool_input": {"to": "專案 [v2]", "message": "hi"}},
            todo_bin=self.ok_bin,
            extra_env={"SENDMESSAGE_PREWAKE_NOW": "1000"},
        )
        calls = self._read_calls()
        self.assertEqual([c["argv"] for c in calls], [["touch", "副把手"], ["touch", "專案 [v2]"]])

    def test_cooldown_10_seconds(self):
        payload = {"tool_name": "SendMessage", "tool_input": {"to": "副把手", "message": "hi"}}
        other = {"tool_name": "SendMessage", "tool_input": {"to": "別人", "message": "hi"}}

        self._run_hook(payload, todo_bin=self.ok_bin, extra_env={"SENDMESSAGE_PREWAKE_NOW": "1000"})
        self._run_hook(payload, todo_bin=self.ok_bin, extra_env={"SENDMESSAGE_PREWAKE_NOW": "1005"})
        self._run_hook(other, todo_bin=self.ok_bin, extra_env={"SENDMESSAGE_PREWAKE_NOW": "1005"})
        self._run_hook(payload, todo_bin=self.ok_bin, extra_env={"SENDMESSAGE_PREWAKE_NOW": "1011"})

        calls = self._read_calls()
        self.assertEqual([c["argv"] for c in calls], [["touch", "副把手"], ["touch", "別人"], ["touch", "副把手"]])

    def test_excluded_targets_and_invalid_inputs_do_not_call_todo(self):
        excluded_tos = [
            "main",
            "main [ref]",
            "a1b2c3d4e5f6a7b8",
            "a0123456",
            "uds:/tmp/claude-123.sock",
            "UDS:/private/tmp/x.sock [ref]",
            "session_01AbcDefGhIjKlMn",
            "sess_01AbcDefGhIj",
            "https://claude.ai/code/session_01AbcDef",
            "12345678-1234-1234-1234-1234567890ab",
            "*",
            "",
            "   ",
            "甲\n乙",
        ]
        for to in excluded_tos:
            self._run_hook(
                {"tool_name": "SendMessage", "tool_input": {"to": to, "message": "hi"}},
                todo_bin=self.ok_bin,
            )
        self._run_hook({"tool_name": "Bash", "tool_input": {"to": "副把手"}}, todo_bin=self.ok_bin)
        self._run_hook({"tool_name": "SendMessage", "tool_input": "not-a-dict"}, todo_bin=self.ok_bin)
        self._run_hook("not valid json", todo_bin=self.ok_bin)
        self._run_hook("", todo_bin=self.ok_bin)
        self.assertEqual(self._read_calls(), [])

    def test_duplicate_name_or_app_closed_or_missing_bin_silent_exit_0(self):
        payload = {"tool_name": "SendMessage", "tool_input": {"to": "同名", "message": "hi"}}
        self._run_hook(payload, todo_bin=self.dup_bin)
        self.assertEqual([c["argv"] for c in self._read_calls()], [["touch", "同名"]])

        self._clear_log()
        missing = os.path.join(self.tmp, "nonexistent-codenv-todo")
        self._run_hook(payload, todo_bin=missing)
        self.assertEqual(self._read_calls(), [])

    def test_timeout_exits_zero_quickly_with_no_stdout(self):
        t0 = time.monotonic()
        self._run_hook(
            {"tool_name": "SendMessage", "tool_input": {"to": "慢格", "message": "hi"}},
            todo_bin=self.slow_bin,
            extra_env={"SENDMESSAGE_PREWAKE_TIMEOUT": "0.5"},
        )
        elapsed = time.monotonic() - t0
        self.assertLess(elapsed, 5.0)

    def test_inherits_instance_env_vars(self):
        extra = {
            "CODENV_BROWSER_DIR": "/private/tmp/test-inst/browser",
            "CODENV_CONVERSATION": "conv-1234",
            "CODENV_STATE_DIR": "/private/tmp/test-inst",
            "CODENV_SCOPED_TOKEN": "scoped-abc",
            "CODENV_SOCKET": "/private/tmp/test-inst/ctl.sock",
        }
        self._run_hook(
            {"tool_name": "SendMessage", "tool_input": {"to": "測試格", "message": "hi"}},
            todo_bin=self.ok_bin,
            extra_env=extra,
        )
        calls = self._read_calls()
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["env"], extra)

    def test_readonly_state_dir_still_touches_and_exits_zero(self):
        ro_parent = os.path.join(self.tmp, "ro")
        os.makedirs(ro_parent, exist_ok=True)
        os.chmod(ro_parent, 0o500)
        try:
            self._run_hook(
                {"tool_name": "SendMessage", "tool_input": {"to": "唯讀測試", "message": "hi"}},
                todo_bin=self.ok_bin,
                extra_env={"SENDMESSAGE_PREWAKE_STATE": os.path.join(ro_parent, "nested")},
            )
            calls = self._read_calls()
            self.assertEqual([c["argv"] for c in calls], [["touch", "唯讀測試"]])
        finally:
            os.chmod(ro_parent, stat.S_IRWXU)

    def test_default_timeout_and_call_chain_exceed_app_touch_limit(self):
        import importlib.util
        import re

        spec = importlib.util.spec_from_file_location("sendmessage_prewake", HOOK)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        app_touch_limit = 20.0
        self.assertGreater(mod.DEFAULT_TIMEOUT_SECS, app_touch_limit)
        self.assertEqual(mod.DEFAULT_TIMEOUT_SECS, 25.0)
        old_env = os.environ.pop("SENDMESSAGE_PREWAKE_TIMEOUT", None)
        try:
            self.assertEqual(mod.timeout_secs(), 25.0)
        finally:
            if old_env is not None:
                os.environ["SENDMESSAGE_PREWAKE_TIMEOUT"] = old_env

        repo_root = os.path.dirname(HERE)
        with open(os.path.join(repo_root, "Sources", "Workbench", "ChatSession.swift"), encoding="utf-8") as f:
            chat_session_src = f.read()
        hook_match = re.search(
            r'sendmessage-prewake\.py.*?"timeout":\s*(\d+)',
            chat_session_src,
            re.DOTALL,
        )
        self.assertIsNotNone(hook_match)
        self.assertGreaterEqual(int(hook_match.group(1)), 30)

        with open(os.path.join(repo_root, "scripts", "codenv-todo"), encoding="utf-8") as f:
            todo_src = f.read()
        app_call_match = re.search(r"def app_call\([^)]*timeout=(\d+)", todo_src)
        self.assertIsNotNone(app_call_match)
        self.assertGreater(int(app_call_match.group(1)), app_touch_limit)


if __name__ == "__main__":
    unittest.main(verbosity=2)
