#!/usr/bin/env python3
"""solo-rtk-hook：單聊天室 rtk 包裝腳本（PreToolUse Bash hook）。

設計原則（不可違反）：
- 僅當指令整條符合嚴格白名單且不含危險旗標時，才轉交給 `rtk hook claude`。
- 指令本身直接呼叫 rtk（第一個 shell 詞的檔名為 `rtk`，或解析失敗但開頭看起來像 rtk）且非純白名單 `rtk <允許指令>` 時，回傳 deny。
- 包裝腳本本身絕不自行回傳 permissionDecision: allow；轉交 rtk 的輸出亦只保留 hookSpecificOutput 的 hookEventName 與 updatedInput，移除任何 decision／permissionDecision 欄位。
- 其他所有情況（含非 Bash、解析失敗、找不到 rtk、rtk 失敗或逾時、沒有 updatedInput、腳本內部錯誤）一律靜默 exit 0 且 stdout 為空。
- Python 3.9 相容，僅使用標準函式庫。
"""
import argparse
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
from typing import Optional, Tuple

DEFAULT_TIMEOUT_SECS = 5.0

# 規格指定之嚴格白名單（僅限 ASCII，拒絕引號、~、$、括號、反斜線、換行、串接、重導向）
_ALLOWLIST_RE = re.compile(
    r"\A(?:git (?:status|log|diff)|ls|swift (?:build|test))(?: [A-Za-z0-9_./=:@^+,%-]+)*\Z",
    re.ASCII,
)

_FORBIDDEN_EXACT_FLAGS = frozenset({
    "--output",
    "--ext-diff",
    "--no-index",
    "--textconv",
})


def timeout_secs() -> float:
    raw = os.environ.get("SOLO_RTK_HOOK_TIMEOUT")
    if raw:
        try:
            v = float(raw)
            if v > 0:
                return v
        except ValueError:
            pass
    return DEFAULT_TIMEOUT_SECS


def is_allowed_command(cmd: object) -> bool:
    if not isinstance(cmd, str) or not cmd:
        return False
    if "\n" in cmd or "\r" in cmd or "\0" in cmd:
        return False
    if _ALLOWLIST_RE.match(cmd) is None:
        return False
    for token in cmd.split(" "):
        if token in _FORBIDDEN_EXACT_FLAGS or token.startswith("--output="):
            return False
    return True


_SHLEX_PUNCT = "<>|;&()"


def _first_shell_word(cmd: str) -> Tuple[bool, Optional[str]]:
    """用 shlex（把 <>|;&() 當分隔）取第一個 shell 詞。回傳 (ok, token)。"""
    lex = shlex.shlex(cmd, posix=True, punctuation_chars=_SHLEX_PUNCT)
    lex.whitespace_split = True
    try:
        token = lex.get_token()
    except ValueError:
        return (False, None)
    return (True, token)


def _looks_like_rtk_start(cmd: str) -> bool:
    """shlex 解析失敗時，保守判斷字串開頭是否看起來在呼叫 rtk。"""
    stripped = cmd.lstrip()
    if not stripped:
        return False
    head = re.split(r"[\s<>|;&()]", stripped, maxsplit=1)[0]
    cleaned = head.replace("'", "").replace('"', "").replace("\\", "")
    if cleaned and os.path.basename(cleaned) == "rtk":
        return True
    if stripped[0] in ("'", '"'):
        unquoted = stripped.replace("'", "").replace('"', "").replace("\\", "")
        seg = re.split(r"[<>|;&()\r\n\0]", unquoted, maxsplit=1)[0].strip()
        if seg.startswith(("/", "./", "../")) and os.path.basename(seg) == "rtk":
            return True
    return False


def is_direct_rtk_call(cmd: str) -> bool:
    """第一個 shell 詞的檔名是 rtk，或解析失敗但字串開頭看起來像 rtk，即算直接呼叫 rtk。"""
    ok, first = _first_shell_word(cmd)
    if not ok:
        return _looks_like_rtk_start(cmd)
    if not first:
        return False
    return os.path.basename(first) == "rtk"


def extract_plain_direct_rtk_remainder(cmd: str) -> Optional[str]:
    """僅當指令為未加引號、無換行／重導向的純 `rtk <args>` 或 `<path>/rtk <args>` 時回傳 `<args>`。"""
    if "\n" in cmd or "\r" in cmd or "\0" in cmd:
        return None
    m = re.match(r"^(?:rtk|[^\s'\"\\<>|;&()]+/rtk) (.+)$", cmd)
    if not m:
        return None
    return m.group(1)


def sanitize_rtk_output(parsed: object) -> Optional[str]:
    """只保留 hookSpecificOutput 的 hookEventName 與 updatedInput；沒有 updatedInput 就回傳 None。"""
    if not isinstance(parsed, dict):
        return None
    hso = parsed.get("hookSpecificOutput")
    if not isinstance(hso, dict):
        return None
    updated_input = hso.get("updatedInput")
    if not isinstance(updated_input, dict) or not updated_input:
        return None
    hook_event_name = hso.get("hookEventName")
    clean_hso = {
        "hookEventName": hook_event_name if isinstance(hook_event_name, str) and hook_event_name else "PreToolUse",
        "updatedInput": updated_input,
    }
    return json.dumps({"hookSpecificOutput": clean_hso}, ensure_ascii=False)


def resolve_rtk_bin() -> Optional[str]:
    override = os.environ.get("SOLO_RTK_BIN")
    if override is not None:
        if override and os.path.isfile(override) and os.access(override, os.X_OK):
            return override
        return None
    found = shutil.which("rtk")
    if found and os.path.isfile(found) and os.access(found, os.X_OK):
        return found
    return None


def deny_payload(reason: str) -> str:
    return json.dumps(
        {
            "hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "deny",
                "permissionDecisionReason": reason,
            }
        },
        ensure_ascii=False,
    )


def _run(argv: list) -> int:
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--engine", default="")
    try:
        ns, _ = parser.parse_known_args(argv)
    except SystemExit:
        return 0

    if ns.engine != "claude":
        return 0

    raw = sys.stdin.read()
    if not raw or not raw.strip():
        return 0
    try:
        data = json.loads(raw)
    except ValueError:
        return 0
    if not isinstance(data, dict) or data.get("tool_name") != "Bash":
        return 0
    tool_input = data.get("tool_input")
    if not isinstance(tool_input, dict):
        return 0
    cmd = tool_input.get("command")
    if not isinstance(cmd, str) or not cmd:
        return 0

    if is_direct_rtk_call(cmd):
        plain_rest = extract_plain_direct_rtk_remainder(cmd)
        if plain_rest is None or not is_allowed_command(plain_rest):
            sys.stdout.write(deny_payload("solo-rtk-hook: disallowed direct rtk command"))
        return 0

    if not is_allowed_command(cmd):
        return 0

    rtk_bin = resolve_rtk_bin()
    if not rtk_bin:
        return 0

    try:
        r = subprocess.run(
            [rtk_bin, "hook", "claude"],
            input=raw,
            capture_output=True,
            text=True,
            timeout=timeout_secs(),
        )
    except (OSError, subprocess.SubprocessError):
        return 0

    if r.returncode != 0 or not r.stdout or not r.stdout.strip():
        return 0
    try:
        parsed = json.loads(r.stdout)
    except ValueError:
        return 0
    sanitized = sanitize_rtk_output(parsed)
    if sanitized is None:
        return 0

    sys.stdout.write(sanitized)
    return 0


def main(argv: Optional[list] = None) -> int:
    try:
        return _run(sys.argv[1:] if argv is None else argv)
    except Exception:
        return 0


if __name__ == "__main__":
    sys.exit(main())
