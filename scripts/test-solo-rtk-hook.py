#!/usr/bin/env python3
"""scripts/solo-rtk-hook.py 的測試矩陣（使用假 rtk 與暫存目錄）。"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest


HERE = os.path.dirname(os.path.realpath(__file__))
HOOK = os.path.join(HERE, "solo-rtk-hook.py")


class SoloRtkHookTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="solo-rtk-hook-")
        self.bin_dir = os.path.join(self.tmp, "bin")
        os.makedirs(self.bin_dir, exist_ok=True)
        self.log_file = os.path.join(self.tmp, "rtk-calls.jsonl")

        self.fake_rtk = self._make_fake_bin(
            "rtk",
            """#!/usr/bin/env python3
import json, os, sys
raw = sys.stdin.read()
data = json.loads(raw)
cmd = data["tool_input"]["command"]
rec = {"argv": sys.argv[1:], "command": cmd}
with open(os.environ["FAKE_RTK_LOG"], "a", encoding="utf-8") as f:
    f.write(json.dumps(rec, ensure_ascii=False) + "\\n")
out = {
    "hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "updatedInput": {"command": "rtk " + cmd},
    }
}
sys.stdout.write(json.dumps(out, ensure_ascii=False))
""",
        )
        self.fail_rtk = self._make_fake_bin(
            "rtk-fail",
            """#!/usr/bin/env python3
import sys
sys.stderr.write("boom\\n")
sys.exit(1)
""",
        )
        self.bad_json_rtk = self._make_fake_bin(
            "rtk-bad-json",
            """#!/usr/bin/env python3
import sys
sys.stdout.write("not json at all")
sys.exit(0)
""",
        )
        self.slow_rtk = self._make_fake_bin(
            "rtk-slow",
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

    def _run_hook(self, payload, rtk_bin=None, engine="claude", extra_env=None, use_path=False):
        env = dict(os.environ)
        env["FAKE_RTK_LOG"] = self.log_file
        if use_path:
            env.pop("SOLO_RTK_BIN", None)
            env["PATH"] = self.bin_dir + ":" + env.get("PATH", "")
        else:
            env["SOLO_RTK_BIN"] = self.fake_rtk if rtk_bin is None else rtk_bin
        if extra_env:
            env.update(extra_env)
        args = [sys.executable, HOOK]
        if engine is not None:
            args += ["--engine", engine]
        stdin_text = payload if isinstance(payload, str) else json.dumps(payload, ensure_ascii=False)
        proc = subprocess.run(
            args,
            input=stdin_text,
            capture_output=True,
            text=True,
            env=env,
            timeout=15,
        )
        self.assertEqual(proc.returncode, 0, msg=f"hook must always exit 0, stderr={proc.stderr!r}")
        return proc

    def _bash(self, cmd):
        return {"tool_name": "Bash", "tool_input": {"command": cmd}}

    def test_allowed_commands_forwarded_to_rtk_hook_claude(self):
        allowed = [
            "git status",
            "git log --oneline",
            "git log -n 10 --format=%H",
            "git diff",
            "git diff HEAD^ Sources/Workbench/ChatSession.swift",
            "ls",
            "ls -la Sources/Workbench",
            "swift build",
            "swift test --filter SoloChatModeTests",
        ]
        for cmd in allowed:
            self._clear_log()
            proc = self._run_hook(self._bash(cmd))
            calls = self._read_calls()
            self.assertEqual(len(calls), 1, msg=f"expected forward for {cmd!r}")
            self.assertEqual(calls[0]["argv"], ["hook", "claude"])
            self.assertEqual(calls[0]["command"], cmd)
            out = json.loads(proc.stdout)
            hso = out["hookSpecificOutput"]
            self.assertEqual(hso["updatedInput"]["command"], "rtk " + cmd)
            self.assertNotEqual(hso.get("permissionDecision"), "allow")

    def test_path_discovery_finds_rtk_in_prepended_path(self):
        proc = self._run_hook(self._bash("git status"), use_path=True)
        calls = self._read_calls()
        self.assertEqual(len(calls), 1)
        out = json.loads(proc.stdout)
        self.assertEqual(out["hookSpecificOutput"]["updatedInput"]["command"], "rtk git status")

    def test_disallowed_commands_not_forwarded_and_silent(self):
        not_forwarded = [
            "lsof",
            "lsof -i :8080",
            "git push",
            "git push origin main",
            "git add -A",
            "git commit -m test",
            "git diff --output=x",
            "git diff --output x",
            "git diff --output=/tmp/out",
            "git diff --ext-diff",
            "git diff --no-index a b",
            "git diff --textconv",
            "git status && rm -rf /",
            "git status; id",
            "git status | cat",
            "git status || true",
            "git status $(id)",
            "ls $(whoami)",
            "git log ${HOME}",
            "ls ${PATH}",
            "git status > /tmp/out",
            "git diff < /tmp/in",
            "git status\n",
            "git status\nid",
            "git status\r\n",
            "git status 'foo'",
            'git status "foo"',
            "git status `id`",
            "ls ~/Desktop",
            "git diff HEAD~1",
            "git status \\",
            "git  status",
            " git status",
            "git status ",
            "rm -rf /tmp/foo",
        ]
        for cmd in not_forwarded:
            self._clear_log()
            proc = self._run_hook(self._bash(cmd))
            self.assertEqual(proc.stdout, "", msg=f"expected empty stdout for {cmd!r}, got {proc.stdout!r}")
            self.assertEqual(self._read_calls(), [], msg=f"rtk must not be called for {cmd!r}")

    def test_direct_rtk_disallowed_commands_return_deny(self):
        denied = [
            "rtk git push",
            "rtk bypass x",
            "rtk run git status",
            "rtk proxy ls",
            "rtk git add -A",
            "rtk git diff --output=x",
            "rtk git diff --output x",
            "rtk git diff --no-index a b",
            "rtk git diff --ext-diff",
            "rtk git diff --textconv",
            "rtk",
            "rtk git status && id",
            "rtk git status\nid",
            "rtk git status\n",
            "\nrtk git status",
            "  rtk git push",
            "/Users/test/.local/share/codenv-solo-tools/bin/rtk git push",
            "/usr/local/bin/rtk bypass ls",
            "./rtk git diff --output=x",
        ]
        for cmd in denied:
            self._clear_log()
            proc = self._run_hook(self._bash(cmd))
            self.assertEqual(self._read_calls(), [], msg=f"rtk must not be called for denied {cmd!r}")
            self.assertTrue(proc.stdout.strip(), msg=f"expected deny JSON for {cmd!r}")
            out = json.loads(proc.stdout)
            hso = out.get("hookSpecificOutput", {})
            self.assertEqual(hso.get("hookEventName"), "PreToolUse", msg=f"for {cmd!r}")
            self.assertEqual(hso.get("permissionDecision"), "deny", msg=f"for {cmd!r}")

    def test_direct_rtk_allowed_commands_silent_no_allow_no_forward(self):
        for cmd in [
            "rtk git status",
            "rtk git log --oneline",
            "/opt/solo/bin/rtk swift test --filter Foo",
        ]:
            self._clear_log()
            proc = self._run_hook(self._bash(cmd))
            self.assertEqual(proc.stdout, "", msg=f"expected silent pass-through for {cmd!r}")
            self.assertEqual(self._read_calls(), [], msg=f"must not double-wrap {cmd!r}")

    def test_non_bash_invalid_inputs_and_rtk_errors_are_silent_exit_zero(self):
        for payload in [
            {"tool_name": "Read", "tool_input": {"file_path": "/tmp/a"}},
            {"tool_name": "SendMessage", "tool_input": {"to": "副把手"}},
            {"tool_name": "Bash", "tool_input": "not-a-dict"},
            {"tool_name": "Bash", "tool_input": {"command": 123}},
            "not valid json",
            "",
        ]:
            proc = self._run_hook(payload)
            self.assertEqual(proc.stdout, "")
            self.assertEqual(self._read_calls(), [])

        # Missing engine or unsupported engine -> silent exit 0
        self.assertEqual(self._run_hook(self._bash("git status"), engine=None).stdout, "")
        self.assertEqual(self._run_hook(self._bash("git status"), engine="unknown").stdout, "")

        # Missing rtk binary -> silent exit 0
        missing = os.path.join(self.tmp, "nonexistent-rtk")
        self.assertEqual(self._run_hook(self._bash("git status"), rtk_bin=missing).stdout, "")

        # rtk exits non-zero -> silent exit 0
        self.assertEqual(self._run_hook(self._bash("git status"), rtk_bin=self.fail_rtk).stdout, "")

        # rtk prints invalid JSON -> silent exit 0
        self.assertEqual(self._run_hook(self._bash("git status"), rtk_bin=self.bad_json_rtk).stdout, "")

        # rtk times out -> silent exit 0 promptly
        t0 = time.monotonic()
        proc = self._run_hook(
            self._bash("git status"),
            rtk_bin=self.slow_rtk,
            extra_env={"SOLO_RTK_HOOK_TIMEOUT": "0.3"},
        )
        self.assertEqual(proc.stdout, "")
        self.assertLess(time.monotonic() - t0, 5.0)

    def test_rtk_output_strips_permission_decision_and_top_level_decision_and_drops_without_updated_input(self):
        # 1. rtk 回傳含 permissionDecision:"allow"、permissionDecisionReason、頂層 decision，必須全部移除，只保留 hookEventName 與 updatedInput
        allow_rtk = self._make_fake_bin(
            "rtk-allow",
            """#!/usr/bin/env python3
import json, sys
out = {
    "decision": "approve",
    "reason": "should-be-stripped",
    "hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": "allow",
        "permissionDecisionReason": "RTK auto-allow",
        "additionalContext": "extra",
        "updatedInput": {"command": "rtk git status"},
    },
}
sys.stdout.write(json.dumps(out, ensure_ascii=False))
""",
        )
        proc = self._run_hook(self._bash("git status"), rtk_bin=allow_rtk)
        self.assertTrue(proc.stdout.strip(), "expected sanitized rewrite JSON")
        out = json.loads(proc.stdout)
        self.assertEqual(set(out.keys()), {"hookSpecificOutput"})
        hso = out["hookSpecificOutput"]
        self.assertEqual(set(hso.keys()), {"hookEventName", "updatedInput"})
        self.assertEqual(hso["hookEventName"], "PreToolUse")
        self.assertEqual(hso["updatedInput"], {"command": "rtk git status"})

        # 2. rtk 回傳沒有 updatedInput（只帶 permissionDecision:"allow" 或空 updatedInput）-> 什麼都不輸出
        no_update_rtk = self._make_fake_bin(
            "rtk-no-update",
            """#!/usr/bin/env python3
import json, sys
out = {
    "decision": "approve",
    "hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": "allow",
        "permissionDecisionReason": "no rewrite",
    },
}
sys.stdout.write(json.dumps(out, ensure_ascii=False))
""",
        )
        proc2 = self._run_hook(self._bash("git status"), rtk_bin=no_update_rtk)
        self.assertEqual(proc2.stdout, "", f"expected empty stdout without updatedInput, got {proc2.stdout!r}")

        empty_update_rtk = self._make_fake_bin(
            "rtk-empty-update",
            """#!/usr/bin/env python3
import json, sys
out = {
    "hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": "allow",
        "updatedInput": {},
    },
}
sys.stdout.write(json.dumps(out, ensure_ascii=False))
""",
        )
        proc3 = self._run_hook(self._bash("git status"), rtk_bin=empty_update_rtk)
        self.assertEqual(proc3.stdout, "", f"expected empty stdout for empty updatedInput, got {proc3.stdout!r}")

    def test_direct_rtk_quoted_redirection_and_parse_error_prefix_return_deny(self):
        denied = [
            '"/tmp/rtk" git push',
            "'rtk' push",
            "rtk>/dev/null git push",
            "rtk>/dev/null git status",
            "rtk;id",
            "rtk|cat",
            "rtk&",
            "rtk(foo)",
            "r't'k git push",
            "\\rtk git push",
            '"/tmp/rtk" git status',
            # shlex 解析失敗但字串開頭看起來是 rtk -> 也必須回 deny
            "'rtk git push",
            '"/tmp/rtk git push',
            "rtk' push",
            "rtk\\",
            'rtk "unclosed',
        ]
        for cmd in denied:
            self._clear_log()
            proc = self._run_hook(self._bash(cmd))
            self.assertEqual(self._read_calls(), [], msg=f"rtk must not be called for {cmd!r}")
            self.assertTrue(proc.stdout.strip(), msg=f"expected deny JSON for {cmd!r}")
            out = json.loads(proc.stdout)
            hso = out.get("hookSpecificOutput", {})
            self.assertEqual(hso.get("hookEventName"), "PreToolUse", msg=f"for {cmd!r}")
            self.assertEqual(hso.get("permissionDecision"), "deny", msg=f"for {cmd!r}")

        # 非 rtk 的解析失敗（例如開頭是 git 或 echo）仍維持靜默 exit 0，不誤判 deny
        for non_rtk in [
            "'git status",
            'git status "unclosed',
            'echo "/tmp/rtk',
            'rtk_helper "unclosed',
        ]:
            self._clear_log()
            proc = self._run_hook(self._bash(non_rtk))
            self.assertEqual(proc.stdout, "", msg=f"expected silent exit 0 for non-rtk {non_rtk!r}, got {proc.stdout!r}")
            self.assertEqual(self._read_calls(), [], msg=f"rtk must not be called for {non_rtk!r}")


if __name__ == "__main__":
    unittest.main(verbosity=2)
