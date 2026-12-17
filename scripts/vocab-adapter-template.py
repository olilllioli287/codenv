#!/usr/bin/env python3
"""複製為私有 adapter 的 run，填入 sync 並設定執行權限。"""
import argparse
import json
import os
from pathlib import Path
import random
import stat
import sys
import tempfile
import time
from urllib.error import HTTPError
from urllib.request import urlopen


def credentials(directory):
    path = directory / "credentials.json"
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return {"token": os.environ["VOCAB_TOKEN"]}
    with os.fdopen(fd, encoding="utf-8") as stream:
        mode = os.fstat(stream.fileno()).st_mode
        if not stat.S_ISREG(mode) or stat.S_IMODE(mode) & ~0o600:
            raise PermissionError()
        return json.load(stream)


def request(req):
    time.sleep(random.uniform(0.8, 1.5))
    try:
        with urlopen(req, timeout=30) as response:
            data = bytearray()
            while True:
                chunk = response.read(65536)
                if not chunk:
                    return bytes(data)
                if len(data) + len(chunk) > 50_000_000:
                    raise ValueError("回應超過上限")
                data.extend(chunk)
    except HTTPError as error:
        if error.code in (401, 403):
            raise SystemExit(77) from None
        raise


def download(req, destination, *, cache):
    base = cache.resolve()
    destination = destination.resolve()
    if base not in destination.parents:
        raise ValueError("音檔路徑超出快取目錄")
    if destination.is_file():
        return
    destination.parent.mkdir(parents=True, exist_ok=True)
    data = request(req)
    stream = tempfile.NamedTemporaryFile(dir=destination.parent, delete=False)
    try:
        with stream:
            stream.write(data)
        os.replace(stream.name, destination)
    finally:
        Path(stream.name).unlink(missing_ok=True)


def sync(cache, auth, source):
    # 回傳完整 decks，每組的 source 都必須等於目錄名。未實作時不可回傳空清單清掉字庫。
    raise NotImplementedError()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["sync"])
    parser.add_argument("--cache", required=True, type=Path)
    args = parser.parse_args()
    directory = Path(__file__).resolve().parent
    try:
        decks = sync(args.cache, credentials(directory), Path(sys.argv[0]).absolute().parent.name)
        print(json.dumps({"version": 2, "decks": decks}, ensure_ascii=False))
    except Exception:
        sys.exit("同步失敗，請檢查私有設定。")


if __name__ == "__main__":
    main()
