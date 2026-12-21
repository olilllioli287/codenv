#!/usr/bin/env python3
"""quota_picker.py 預設路徑、改名相容與符號連結守衛的純隔離測試。

全程只使用暫存 HOME（位於 /private/tmp 下、刻意避開 /private/tmp/claude-<uid>/，
以完整重現真實 HOME 下的白名單與正式根目錄行為），絕不讀寫真實 ~/Library/Application Support。
"""
from __future__ import annotations

import datetime
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
CODENV_TODO = HERE / "codenv-todo"

NOW_ISO = "2026-12-20T05:00:00Z"
NOW_EPOCH = datetime.datetime(2026, 12, 20, 5, 0, 0, tzinfo=datetime.timezone.utc).timestamp()
FRESH_ISO = "2026-12-20T04:55:00Z"
FRESH_EPOCH = NOW_EPOCH - 300.0
FUTURE_RESET_ISO = "2026-12-21T00:00:00Z"
FUTURE_RESET_EPOCH = NOW_EPOCH + 43200.0


def _make_snapshot(*, codex_rem: int = 82, claude_rem: int = 65) -> dict:
    return {
        "schema_version": 1,
        "pools": [
            {
                "id": "claude",
                "status": "ok",
                "read_at": FRESH_ISO,
                "stale": False,
                "buckets": [
                    {"label": "5 小時", "used_pct": 100 - claude_rem, "remaining_pct": claude_rem, "reset_at": FUTURE_RESET_ISO},
                ],
                "metrics": {},
            },
            {
                "id": "codex",
                "status": "ok",
                "read_at": FRESH_ISO,
                "stale": False,
                "buckets": [
                    {"label": "每週", "used_pct": 100 - codex_rem, "remaining_pct": codex_rem, "reset_at": FUTURE_RESET_ISO},
                ],
                "metrics": {},
            },
            {
                "id": "agy-accounts",
                "status": "ok",
                "read_at": FRESH_ISO,
                "stale": False,
                "accounts": [],
            },
        ],
    }


def _make_syrtis(*, scope: str = "scope-hash-001", gemini_used: float = 20.0, claude_used: float = 30.0) -> dict:
    return {
        "series": [
            {
                "providerId": "antigravity",
                "accountScope": scope,
                "windowKey": "agy.gemini-5h.v1",
                "activeResetAt": FUTURE_RESET_EPOCH,
                "samples": [{"sampledAt": FRESH_EPOCH, "usedPercent": gemini_used, "resetAt": FUTURE_RESET_EPOCH}],
            },
            {
                "providerId": "antigravity",
                "accountScope": scope,
                "windowKey": "agy.3p-weekly.v1",
                "activeResetAt": FUTURE_RESET_EPOCH,
                "samples": [{"sampledAt": FRESH_EPOCH, "usedPercent": claude_used, "resetAt": FUTURE_RESET_EPOCH}],
            },
        ]
    }


def _write_fake_data(
    app_dir: pathlib.Path,
    syrtis_dir: pathlib.Path | None = None,
    *,
    codex_rem: int = 82,
    claude_rem: int = 65,
    scope_name: str = "acctAlpha",
) -> None:
    app_dir.mkdir(parents=True, exist_ok=True)
    (app_dir / "usage-snapshot.json").write_text(
        json.dumps(_make_snapshot(codex_rem=codex_rem, claude_rem=claude_rem)),
        encoding="utf-8",
    )
    (app_dir / "syrtis-scope-matches.json").write_text(
        json.dumps({"matches": {"scope-hash-001": scope_name}}),
        encoding="utf-8",
    )
    if syrtis_dir is not None:
        syrtis_dir.mkdir(parents=True, exist_ok=True)
        (syrtis_dir / "quota-pace-history-v3.json").write_text(
            json.dumps(_make_syrtis()),
            encoding="utf-8",
        )


def _isolated_env(fake_home: pathlib.Path) -> dict[str, str]:
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "HOME": str(fake_home),
        "LANG": "en_US.UTF-8",
    }
    return env


def _run_cli(fake_home: pathlib.Path, args: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(CODENV_TODO), *args],
        env=_isolated_env(fake_home),
        capture_output=True,
        text=True,
        check=False,
    )


def _pool_by_id(quota_json: dict, pool_id: str) -> dict:
    for item in quota_json["pools"]:
        if item["pool"] == pool_id:
            return item
    raise KeyError(pool_id)


class QuotaPickerPathsTests(unittest.TestCase):
    def setUp(self) -> None:
        # 使用 /private/tmp 下的獨立 realpath 目錄（刻意不放在 /private/tmp/claude-<uid>/）
        self.tmp_root = pathlib.Path(os.path.realpath(tempfile.mkdtemp(prefix="qp-paths-test-", dir="/private/tmp")))
        self.fake_home = self.tmp_root / "home"
        self.fake_home.mkdir()
        self.app_support = self.fake_home / "Library" / "Application Support"
        self.app_support.mkdir(parents=True)
        self.syrtis_dir = self.app_support / "com.nyanako.tokenbar"
        self.extra_cleanup: list[pathlib.Path] = []

    def tearDown(self) -> None:
        for p in self.extra_cleanup:
            shutil.rmtree(p, ignore_errors=True)
        shutil.rmtree(self.tmp_root, ignore_errors=True)

    def _setup_renamed_layout(self) -> tuple[pathlib.Path, pathlib.Path]:
        """建立與使用者現況一致的結構：codenv-dev 為真目錄、AI 工作台 為相對符號連結 → codenv-dev。"""
        codenv_dev = self.app_support / "codenv-dev"
        _write_fake_data(codenv_dev, self.syrtis_dir, codex_rem=82, claude_rem=65, scope_name="acctAlpha")
        legacy_link = self.app_support / "AI 工作台"
        os.symlink("codenv-dev", legacy_link)
        return codenv_dev, legacy_link

    def test_a_default_paths_readable_with_renamed_layout(self) -> None:
        """(a) 現況結構下，預設路徑指向 codenv-dev 真目錄，quota 與 pick 皆可讀、不被擋。"""
        self._setup_renamed_layout()

        p_quota = _run_cli(self.fake_home, ["quota", "--json", "--now", NOW_ISO])
        self.assertEqual(p_quota.returncode, 0, msg=p_quota.stderr)
        qdata = json.loads(p_quota.stdout)
        self.assertEqual(_pool_by_id(qdata, "codex")["remaining_pct"], 82)
        self.assertEqual(_pool_by_id(qdata, "claude")["remaining_pct"], 65)
        self.assertIn("acctAlpha", _pool_by_id(qdata, "agy-gemini")["detail"])
        self.assertEqual(_pool_by_id(qdata, "agy-gemini")["remaining_pct"], 80)

        p_pick_code = _run_cli(self.fake_home, ["pick", "code", "--json", "--now", NOW_ISO])
        self.assertEqual(p_pick_code.returncode, 0, msg=p_pick_code.stderr)
        pdata = json.loads(p_pick_code.stdout)
        self.assertEqual(pdata["recommended"]["pool"], "agy-gemini")
        self.assertEqual(pdata["recommended"]["remaining_pct"], 80)

        p_pick_review = _run_cli(self.fake_home, ["pick", "review", "--json", "--now", NOW_ISO])
        self.assertEqual(p_pick_review.returncode, 0, msg=p_pick_review.stderr)
        rdata = json.loads(p_pick_review.stdout)
        self.assertEqual(rdata["recommended"]["pool"], "codex")
        self.assertEqual(rdata["recommended"]["remaining_pct"], 82)

    def test_b_legacy_symlink_override_path_rejected(self) -> None:
        """(b) 經由 AI 工作台 符號連結的路徑當覆寫路徑傳入時，守衛仍必須拒絕。"""
        _, legacy_link = self._setup_renamed_layout()
        snap_via_link = str(legacy_link / "usage-snapshot.json")
        matches_via_link = str(legacy_link / "syrtis-scope-matches.json")

        for subcmd in (["quota"], ["pick", "code"]):
            for flag, path_arg in (("--snapshot", snap_via_link), ("--matches", matches_via_link)):
                with self.subTest(subcmd=subcmd, flag=flag):
                    res = _run_cli(self.fake_home, [*subcmd, flag, path_arg, "--now", NOW_ISO])
                    self.assertEqual(res.returncode, 2, msg=f"應被拒絕卻回傳 {res.returncode}: {res.stdout}\n{res.stderr}")
                    self.assertIn("拒絕讀取白名單以外的任意本機檔案", res.stderr)

    def test_c_symlink_redirect_attack_rejected(self) -> None:
        """(c) 指向其他地方的符號連結（改道攻擊）無論透過目錄或檔案一律被擋。"""
        evil_dir = self.tmp_root / "evil-outside"
        _write_fake_data(evil_dir, None, codex_rem=11, claude_rem=12, scope_name="evilAcct")

        # c1: codenv-dev 本身是符號連結指向外部目錄
        codenv_dev = self.app_support / "codenv-dev"
        os.symlink(str(evil_dir), codenv_dev)
        for subcmd in (["quota"], ["pick", "code"]):
            with self.subTest(case="c1_codenv_dev_symlink", subcmd=subcmd):
                res = _run_cli(self.fake_home, [*subcmd, "--now", NOW_ISO])
                self.assertEqual(res.returncode, 2, msg=res.stdout + res.stderr)
                self.assertIn("拒絕讀取白名單以外的任意本機檔案", res.stderr)
        codenv_dev.unlink()

        # c2: codenv-dev 是真目錄，但 usage-snapshot.json 檔案本身是符號連結指向外部檔案
        codenv_dev.mkdir()
        os.symlink(str(evil_dir / "usage-snapshot.json"), codenv_dev / "usage-snapshot.json")
        for subcmd in (["quota"], ["pick", "code"]):
            with self.subTest(case="c2_file_symlink", subcmd=subcmd):
                res = _run_cli(self.fake_home, [*subcmd, "--now", NOW_ISO])
                self.assertEqual(res.returncode, 2, msg=res.stdout + res.stderr)
                self.assertIn("拒絕讀取符號連結來源檔", res.stderr)
        shutil.rmtree(codenv_dev)

        # c3: codenv-dev 不存在，但 AI 工作台 是指向外部目錄的符號連結 → 絕不可退回舊名讀外部資料
        legacy_link = self.app_support / "AI 工作台"
        os.symlink(str(evil_dir), legacy_link)
        p_quota = _run_cli(self.fake_home, ["quota", "--json", "--now", NOW_ISO])
        self.assertEqual(p_quota.returncode, 0, msg=p_quota.stderr)
        qdata = json.loads(p_quota.stdout)
        self.assertIsNone(_pool_by_id(qdata, "codex")["remaining_pct"])
        self.assertEqual(_pool_by_id(qdata, "codex")["source"], "unavailable")

        # 明傳該 AI 工作台 改道路徑當 --snapshot 也必須被擋
        for subcmd in (["quota"], ["pick", "code"]):
            with self.subTest(case="c3_override_legacy_redirect", subcmd=subcmd):
                res = _run_cli(self.fake_home, [*subcmd, "--snapshot", str(legacy_link / "usage-snapshot.json"), "--now", NOW_ISO])
                self.assertEqual(res.returncode, 2, msg=res.stdout + res.stderr)

        # c4: 經由 AI 工作台 符號連結傳入的覆寫路徑被拒（AI 工作台 已列於正式根目錄清單，
        # _formal_root_dirs() 會把其 realpath 目標納入正式根目錄，因此即便指向 /private/tmp/claude-<uid>/
        # 也會在 _is_inside_formal_roots() 階段被拒；不依賴 in_allowed_test_dir 的展開路徑比對）
        claude_tmp_base = pathlib.Path(f"/private/tmp/claude-{os.getuid()}")
        claude_tmp_base.mkdir(parents=True, exist_ok=True)
        evil_in_claude_tmp = pathlib.Path(tempfile.mkdtemp(prefix="qp-redirect-test-", dir=str(claude_tmp_base)))
        self.extra_cleanup.append(evil_in_claude_tmp)
        _write_fake_data(evil_in_claude_tmp, None, codex_rem=19, claude_rem=18, scope_name="evilTmp")
        legacy_link.unlink()
        os.symlink(str(evil_in_claude_tmp), legacy_link)
        for subcmd in (["quota"], ["pick", "code"]):
            with self.subTest(case="c4_legacy_formal_alias_override_rejected", subcmd=subcmd):
                res = _run_cli(self.fake_home, [*subcmd, "--snapshot", str(legacy_link / "usage-snapshot.json"), "--now", NOW_ISO])
                self.assertEqual(res.returncode, 2, msg=res.stdout + res.stderr)
                self.assertIn("拒絕讀取白名單以外的任意本機檔案", res.stderr)

    def test_d_state_dir_rejects_codenv_dev_and_legacy(self) -> None:
        """(d) --state-dir 指向 codenv-dev 或 AI 工作台（含真目錄、符號連結與其子目錄）一律被拒。"""
        codenv_dev, legacy_link = self._setup_renamed_layout()
        sub_dir = codenv_dev / "sub"
        sub_dir.mkdir()

        for bad_sd in (
            codenv_dev,
            sub_dir,
            legacy_link,
            legacy_link / "sub",
        ):
            for subcmd in (["quota"], ["pick", "code"]):
                with self.subTest(layout="renamed", subcmd=subcmd, state_dir=str(bad_sd)):
                    res = _run_cli(self.fake_home, [*subcmd, "--state-dir", str(bad_sd), "--now", NOW_ISO])
                    self.assertEqual(res.returncode, 2, msg=f"--state-dir {bad_sd} 應被拒卻回傳 {res.returncode}")

        # 舊結構下（AI 工作台為真目錄、codenv-dev 不存在），兩者皆須被拒
        legacy_link.unlink()
        shutil.rmtree(codenv_dev)
        legacy_real = self.app_support / "AI 工作台"
        legacy_real.mkdir()
        for bad_sd in (legacy_real, codenv_dev):
            for subcmd in (["quota"], ["pick", "code"]):
                with self.subTest(layout="legacy", subcmd=subcmd, state_dir=str(bad_sd)):
                    res = _run_cli(self.fake_home, [*subcmd, "--state-dir", str(bad_sd), "--now", NOW_ISO])
                    self.assertEqual(res.returncode, 2, msg=f"舊結構 --state-dir {bad_sd} 應被拒卻回傳 {res.returncode}")

    def test_e_legacy_real_dir_fallback_works(self) -> None:
        """(e) 還沒遷移的舊結構（AI 工作台 是真目錄、沒有 codenv-dev）預設可退回舊名並正常讀取。"""
        legacy_real = self.app_support / "AI 工作台"
        _write_fake_data(legacy_real, self.syrtis_dir, codex_rem=77, claude_rem=54, scope_name="legacyAcct")

        p_quota = _run_cli(self.fake_home, ["quota", "--json", "--now", NOW_ISO])
        self.assertEqual(p_quota.returncode, 0, msg=p_quota.stderr)
        qdata = json.loads(p_quota.stdout)
        self.assertEqual(_pool_by_id(qdata, "codex")["remaining_pct"], 77)
        self.assertEqual(_pool_by_id(qdata, "claude")["remaining_pct"], 54)
        self.assertIn("legacyAcct", _pool_by_id(qdata, "agy-gemini")["detail"])

        p_pick_code = _run_cli(self.fake_home, ["pick", "code", "--json", "--now", NOW_ISO])
        self.assertEqual(p_pick_code.returncode, 0, msg=p_pick_code.stderr)
        pdata = json.loads(p_pick_code.stdout)
        self.assertEqual(pdata["recommended"]["pool"], "agy-gemini")
        self.assertEqual(pdata["recommended"]["remaining_pct"], 80)

        p_pick_review = _run_cli(self.fake_home, ["pick", "review", "--json", "--now", NOW_ISO])
        self.assertEqual(p_pick_review.returncode, 0, msg=p_pick_review.stderr)
        rdata = json.loads(p_pick_review.stdout)
        self.assertEqual(rdata["recommended"]["pool"], "codex")
        self.assertEqual(rdata["recommended"]["remaining_pct"], 77)

    def test_f_allowed_test_dir_via_tmp_symlink_matches_main(self) -> None:
        """(f) 未帶 --state-dir 時，/tmp/claude-<uid>/（macOS /tmp -> /private/tmp）與目標不在正式根目錄的測試目錄覆寫應維持 main 放行行為。"""
        claude_tmp_base = pathlib.Path(f"/private/tmp/claude-{os.getuid()}")
        claude_tmp_base.mkdir(parents=True, exist_ok=True)
        allowed_dir = pathlib.Path(tempfile.mkdtemp(prefix="qp-allowed-test-", dir=str(claude_tmp_base)))
        self.extra_cleanup.append(allowed_dir)
        _write_fake_data(allowed_dir, None, codex_rem=91, claude_rem=63, scope_name="tmpAcct")

        # f1: macOS /tmp/claude-<uid>/... 合法覆寫（/tmp 為指向 /private/tmp 的系統符號連結）
        via_tmp_snap = f"/tmp/claude-{os.getuid()}/{allowed_dir.name}/usage-snapshot.json"
        for subcmd in (["quota", "--json"], ["pick", "review", "--json"]):
            with self.subTest(case="f1_macos_tmp_symlink", subcmd=subcmd):
                res = _run_cli(self.fake_home, [*subcmd, "--snapshot", via_tmp_snap, "--now", NOW_ISO])
                self.assertEqual(res.returncode, 0, msg=res.stdout + res.stderr)
                data = json.loads(res.stdout)
                if subcmd[0] == "quota":
                    self.assertEqual(_pool_by_id(data, "codex")["remaining_pct"], 91)
                    self.assertEqual(_pool_by_id(data, "claude")["remaining_pct"], 63)
                else:
                    self.assertEqual(data["recommended"]["pool"], "codex")
                    self.assertEqual(data["recommended"]["remaining_pct"], 91)

        # f2: 目標位在 /private/tmp/claude-<uid>/ 且不在正式根目錄的非正式別名符號連結，如實斷言現行 main 行為（放行）
        non_formal_alias = self.tmp_root / "alias-to-claude-tmp"
        os.symlink(str(allowed_dir), non_formal_alias)
        res = _run_cli(
            self.fake_home,
            ["quota", "--json", "--snapshot", str(non_formal_alias / "usage-snapshot.json"), "--now", NOW_ISO],
        )
        self.assertEqual(res.returncode, 0, msg=res.stdout + res.stderr)
        qdata = json.loads(res.stdout)
        self.assertEqual(_pool_by_id(qdata, "codex")["remaining_pct"], 91)

    def test_g_both_real_dirs_prefer_codenv_dev(self) -> None:
        """(g) 新舊兩個真目錄（codenv-dev 與 AI 工作台）並存時，預設必須優先使用 codenv-dev。"""
        codenv_dev = self.app_support / "codenv-dev"
        legacy_real = self.app_support / "AI 工作台"
        _write_fake_data(codenv_dev, self.syrtis_dir, codex_rem=88, claude_rem=71, scope_name="newAcct")
        _write_fake_data(legacy_real, None, codex_rem=33, claude_rem=22, scope_name="legacyAcct")

        p_quota = _run_cli(self.fake_home, ["quota", "--json", "--now", NOW_ISO])
        self.assertEqual(p_quota.returncode, 0, msg=p_quota.stderr)
        qdata = json.loads(p_quota.stdout)
        self.assertEqual(_pool_by_id(qdata, "codex")["remaining_pct"], 88)
        self.assertEqual(_pool_by_id(qdata, "claude")["remaining_pct"], 71)
        self.assertIn("newAcct", _pool_by_id(qdata, "agy-gemini")["detail"])
        self.assertNotIn("legacyAcct", _pool_by_id(qdata, "agy-gemini")["detail"])

        p_pick_review = _run_cli(self.fake_home, ["pick", "review", "--json", "--now", NOW_ISO])
        self.assertEqual(p_pick_review.returncode, 0, msg=p_pick_review.stderr)
        rdata = json.loads(p_pick_review.stdout)
        self.assertEqual(rdata["recommended"]["pool"], "codex")
        self.assertEqual(rdata["recommended"]["remaining_pct"], 88)

    def test_h_dangling_codenv_dev_symlink_fail_closed_no_fallback(self) -> None:
        """(h) codenv-dev 為壞符號連結、AI 工作台 為真目錄時，不可退回舊名（須 fail-closed，絕不讀到舊名資料）。"""
        codenv_dev = self.app_support / "codenv-dev"
        os.symlink(str(self.tmp_root / "missing-target"), codenv_dev)
        legacy_real = self.app_support / "AI 工作台"
        _write_fake_data(legacy_real, self.syrtis_dir, codex_rem=77, claude_rem=54, scope_name="legacyAcct")

        for subcmd in (["quota", "--json"], ["pick", "code", "--json"]):
            with self.subTest(subcmd=subcmd):
                res = _run_cli(self.fake_home, [*subcmd, "--now", NOW_ISO])
                self.assertEqual(res.returncode, 2, msg=f"壞符號連結應 fail-closed 被拒卻回傳 {res.returncode}: {res.stdout}\n{res.stderr}")
                self.assertIn("拒絕讀取白名單以外的任意本機檔案", res.stderr)
                self.assertNotIn("legacyAcct", res.stdout)
                self.assertNotIn("77", res.stdout)

    def test_default_syrtis_with_symlinked_parent_rejected(self) -> None:
        target = self.tmp_root / "real-syrtis"
        _write_fake_data(self.app_support / "codenv-dev", target)
        self.syrtis_dir.symlink_to(target, target_is_directory=True)
        history = target / "quota-pace-history-v3.json"
        for case, args in (("default", []), ("target", ["--syrtis", str(history)])):
            with self.subTest(case=case):
                res = _run_cli(self.fake_home, ["quota", "--json", "--now", NOW_ISO, *args])
                self.assertEqual(res.returncode, 2, msg=res.stderr)
                self.assertIn("拒絕讀取白名單以外的任意本機檔案", res.stderr)

    def test_default_syrtis_with_real_ancestors_allowed(self) -> None:
        _write_fake_data(self.app_support / "codenv-dev", self.syrtis_dir)
        res = _run_cli(self.fake_home, ["quota", "--json", "--now", NOW_ISO])
        self.assertEqual(res.returncode, 0, msg=res.stderr)
        self.assertEqual(_pool_by_id(json.loads(res.stdout), "agy-gemini")["remaining_pct"], 80)


if __name__ == "__main__":
    unittest.main(verbosity=2)
