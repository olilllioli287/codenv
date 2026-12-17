#!/usr/bin/env python3
"""傳入除錯執行檔路徑，只執行啟動前的隔離探針。"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def main(binary):
    with tempfile.TemporaryDirectory(prefix="shutdown-probe-") as tmp:
        root = Path(tmp).resolve()
        fake = root / "fake-agy"
        fake.write_text('#!/bin/sh\ntouch "$CODENV_STATE_DIR/invoked"\nexit 99\n')
        fake.chmod(0o700)
        files = [root / name for name in ("state.json", "collab.json", "unattended.json")]
        marker = b'{"fixture":"PRIVATE_FIXTURE"}'
        for file in files:
            file.write_bytes(marker)
        env = {k: v for k, v in os.environ.items() if not k.startswith("CODENV_")}
        env.update(CODENV_STATE_DIR=tmp, CODENV_COMPACT_DIR=str(root / "compact"))
        subprocess.run([binary, "--state-dir", str(root), "--claude-home", str(root / "claude"),
                        "--agy-bin", str(fake), "--shutdown-capsule-probe"],
                       env=env, check=True, timeout=30)
        for file in files:
            assert file.read_bytes() == marker
        assert not (root / "invoked").exists()
        data = (root / "shutdown-capsule.json").read_bytes()
        assert b"PRIVATE_FIXTURE" not in data
        assert json.loads(data)["stage"] == "acknowledged"
        print("收工隔離探針通過")


if __name__ == "__main__":
    main(sys.argv[1])
