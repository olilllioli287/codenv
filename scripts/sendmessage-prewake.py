#!/usr/bin/env python3
"""SendMessage 的 PreToolUse hook：傳訊息前先呼叫 codenv-todo touch 叫醒收件聊天室並重置閒置計時。

設計原則（不可違反）：
- 任何情況都 exit 0 且 stdout 不輸出任何東西（絕不回 permissionDecision、絕不擋）。
- 只處理 tool_name == "SendMessage" 且 tool_input.to 為「名字」型的收件者（去掉尾端 " [ref]"）。
- 排除 main、子代理 ID（a 開頭接長十六進位）、uds: 開頭、雲端 session ID、網址、UUID、*。
- 同一收件者 10 秒內只呼叫一次 touch；單次最多等 25 秒。
- 沿用本程序環境變數（測試實例的 CODENV_BROWSER_DIR / CODENV_SOCKET / CODENV_SCOPED_TOKEN 等不會打到正式 codenv）。
- Python 3.9 相容，僅使用標準函式庫。
"""
import json
import os
import re
import subprocess
import sys
import time
from typing import Optional

COOLDOWN_SECS = 10.0
STATE_PRUNE_SECS = 300.0
DEFAULT_TIMEOUT_SECS = 25.0

_TRAILING_REF_RE = re.compile(r"\s+\[ref\]$")
_URI_RE = re.compile(r"^[a-zA-Z][a-zA-Z0-9+.-]*://")
_SUBAGENT_ID_RE = re.compile(r"a[0-9a-f]{7,}")
_CLOUD_SESSION_RE = re.compile(r"(?:session|sess|cse)_[A-Za-z0-9_-]{8,}")
_UUID_RE = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")


def now() -> float:
    raw = os.environ.get("SENDMESSAGE_PREWAKE_NOW")
    if raw:
        try:
            return float(raw)
        except ValueError:
            pass
    return time.time()


def timeout_secs() -> float:
    raw = os.environ.get("SENDMESSAGE_PREWAKE_TIMEOUT")
    if raw:
        try:
            v = float(raw)
            if v > 0:
                return v
        except ValueError:
            pass
    return DEFAULT_TIMEOUT_SECS


def extract_target_name(raw_to: object) -> Optional[str]:
    if not isinstance(raw_to, str):
        return None
    if "\r" in raw_to or "\n" in raw_to or "\0" in raw_to:
        return None
    s = raw_to.strip()
    if not s:
        return None
    if s.lower().startswith("uds:"):
        return None
    name = _TRAILING_REF_RE.sub("", s).strip()
    if not name or name == "*" or name == "main":
        return None
    if name.lower().startswith("uds:"):
        return None
    if _URI_RE.match(name):
        return None
    if _SUBAGENT_ID_RE.fullmatch(name):
        return None
    if _CLOUD_SESSION_RE.fullmatch(name):
        return None
    if _UUID_RE.fullmatch(name):
        return None
    return name


def state_dir() -> str:
    explicit = os.environ.get("SENDMESSAGE_PREWAKE_STATE")
    if explicit:
        return explicit
    sd = os.environ.get("CODENV_STATE_DIR")
    if sd:
        return os.path.join(sd, "sendmessage-prewake")
    bd = os.environ.get("CODENV_BROWSER_DIR")
    if bd:
        return os.path.join(os.path.dirname(bd.rstrip("/")), "sendmessage-prewake")
    return os.path.join(os.path.expanduser("~"), ".local", "state", "sendmessage-prewake")


def load_state(path: str) -> dict:
    try:
        with open(path, "r", encoding="utf-8") as f:
            d = json.load(f)
        return d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        return {}


def save_state(path: str, state: dict, t: float) -> None:
    pruned = {
        k: v
        for k, v in state.items()
        if isinstance(k, str) and isinstance(v, (int, float)) and 0 <= t - v < STATE_PRUNE_SECS
    }
    tmp = "%s.%d.tmp" % (path, os.getpid())
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(pruned, f, ensure_ascii=False)
    os.replace(tmp, path)


def resolve_todo_bin() -> str:
    override = os.environ.get("CODENV_TODO_BIN")
    if override:
        return override
    sibling = os.path.join(os.path.dirname(os.path.realpath(__file__)), "codenv-todo")
    if os.path.isfile(sibling) and os.access(sibling, os.X_OK):
        return sibling
    return "codenv-todo"


def _run() -> int:
    raw = sys.stdin.read()
    if not raw or not raw.strip():
        return 0
    try:
        data = json.loads(raw)
    except ValueError:
        return 0
    if not isinstance(data, dict) or data.get("tool_name") != "SendMessage":
        return 0
    tool_input = data.get("tool_input")
    if not isinstance(tool_input, dict):
        return 0
    name = extract_target_name(tool_input.get("to"))
    if not name:
        return 0

    t = now()
    sfile = None  # type: Optional[str]
    state = {}
    try:
        sdir = state_dir()
        os.makedirs(sdir, mode=0o700, exist_ok=True)
        sfile = os.path.join(sdir, "last-touch.json")
        state = load_state(sfile)
        last = state.get(name)
        if isinstance(last, (int, float)) and 0 <= t - last < COOLDOWN_SECS:
            return 0
    except OSError:
        sfile = None

    bin_ = resolve_todo_bin()
    try:
        r = subprocess.run(
            [bin_, "touch", name],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=timeout_secs(),
        )
    except (OSError, subprocess.SubprocessError):
        return 0

    if r.returncode == 0 and sfile is not None:
        state[name] = t
        try:
            save_state(sfile, state, t)
        except OSError:
            pass
    return 0


def main() -> int:
    try:
        return _run()
    except Exception:
        return 0


if __name__ == "__main__":
    sys.exit(main())
