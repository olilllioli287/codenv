#!/usr/bin/env python3
"""主 repo 這邊的發布腳本測試：用本機假 repo 與假的 gh，不連網。跑法：python3 scripts/notarize/test_notarize.py"""
import hashlib
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
TAG, SHA = "v00.10.09", "a" * 40
# 假的 gh：把 Release 清單放在 rel.json，會改動的指令記進 log
GH = r'''#!/bin/bash
cd "$FAKE"
Q=""; for ((i=1;i<=$#;i++)); do [ "${!i}" != --jq ] || { j=$((i+1)); Q="${!j}"; }; done
case "$1 $2" in
  "release list") [ -f rel.json ] || exit 1; cat rel.json ;;
  "release view") A='[]'; [ ! -s published.dmg ] || A='[{"name":"codenv-00.10.09.dmg"}]'; echo "{\"assets\":$A}" | jq -r "$Q" ;;
  "release download") cp published.dmg "${7}/codenv-00.10.09.dmg" ;;
  "release "*) echo "$*" >> log ;;
  "api "*) case "$2" in */jobs*) cat jobs.json ;; */artifacts/*) cat art.json ;; *) cat run.json ;; esac ;;
esac
'''


class Case(unittest.TestCase):
    def setUp(self):
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.dir = t.name
        self.write("bin/gh", GH, 0o755)
        self.env = dict(os.environ, PATH=self.dir + "/bin:" + os.environ["PATH"], FAKE=self.dir, TMPDIR=self.dir)

    def write(self, name, text, mode=0o644):
        p = os.path.join(self.dir, name)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w") as f:
            f.write(text)
        os.chmod(p, mode)
        return p

    def run_(self, script, *a):
        r = subprocess.run([os.path.join(HERE, script)] + list(a), env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)
        self.out, self.err = r.stdout, r.stderr
        return r.returncode

    # ---- check_run.sh
    def check_run(self, run=None, jobs="success", art=None, ids=("7", "8")):
        r = {"path": ".github/workflows/notarize.yml", "event": "workflow_dispatch", "head_branch": "main", "display_title": "notarize %s %s" % (TAG, SHA),
             "repository": {"full_name": "o/r"}, "head_repository": {"full_name": "o/r"}}
        r.update(run or {})
        self.write("run.json", json.dumps(r))
        self.write("jobs.json", json.dumps({"jobs": [{"name": "sign", "conclusion": jobs}]}))
        self.write("art.json", json.dumps(dict({"name": "signed-dmg", "workflow_run": {"id": 7}}, **(art or {}))))
        return self.run_("check_run.sh", "o/r", ids[0], ids[1], TAG, SHA)

    def test_check_run(self):
        self.assertEqual(self.check_run(), 0, self.err)
        for run in ({"path": ".github/workflows/selftest.yml"}, {"event": "push"}, {"head_branch": "x"}, {"display_title": "notarize v00.10.08 " + SHA},
                    {"head_repository": {"full_name": "evil/r"}}):
            self.assertEqual(self.check_run(run=run), 1, run)
        for j in ("skipped", "failure", None):
            self.assertEqual(self.check_run(jobs=j), 1, j)
        self.assertEqual(self.check_run(art={"name": "unsigned"}), 1)
        self.assertEqual(self.check_run(art={"workflow_run": {"id": 6}}), 1)
        self.assertEqual(self.check_run(ids=("7/../8", "8")), 1)

    # ---- publish_release.sh
    def publish(self, rel, sha=None, published=None, pre=None):
        self.env.pop("NOTARIZE_PRERELEASE", None)
        if pre is not None:
            self.env["NOTARIZE_PRERELEASE"] = pre
        rel = rel if rel is None else [dict({"isPrerelease": False}, **r) for r in rel]
        dmg = self.write("out/codenv-00.10.09.dmg", "dmg")
        self.write("log", "")
        if rel is None:
            if os.path.exists(self.dir + "/rel.json"):
                os.remove(self.dir + "/rel.json")
        else:
            self.write("rel.json", json.dumps(rel))
        self.write("published.dmg", published or "")
        rc = self.run_("publish_release.sh", TAG, dmg, sha or hashlib.sha256(b"dmg").hexdigest(), self.write("notes.md", "n"))
        with open(self.dir + "/log") as f:
            self.log = f.read()
        return rc

    def test_publish(self):
        old = {"tagName": "v00.10.07", "isDraft": False, "isLatest": True}
        self.assertEqual(self.publish([old]), 0, self.err)
        self.assertEqual([x.split()[1] for x in self.log.splitlines()], ["create", "upload", "edit"])
        self.assertIn("--draft ", self.log.splitlines()[0])
        self.assertIn("--verify-tag", self.log.splitlines()[0])
        self.assertTrue(self.log.splitlines()[2].endswith("--draft=false --prerelease=false --latest"))
        self.assertEqual(self.publish([dict(old, tagName="v00.11.00")]), 0)       # 補發舊版，不搶「最新」
        self.assertTrue(self.log.strip().endswith("--latest=false"))
        self.assertEqual(self.publish([old, {"tagName": TAG, "isDraft": True, "isLatest": False}]), 0)   # 上次做到一半
        self.assertEqual([x.split()[1] for x in self.log.splitlines()], ["upload", "edit"])
        draft = [old, {"tagName": TAG, "isDraft": True, "isLatest": False}]
        self.assertEqual(self.publish(draft, published="dmg"), 0, self.err)       # 檔案已傳完、只差公開
        self.assertEqual([x.split()[1] for x in self.log.splitlines()], ["edit"])
        self.assertEqual(self.publish(draft, published="other"), 1)               # 草稿裡是別的檔案：不蓋
        self.assertEqual(self.log, "")

    def test_publish_same_version(self):
        done = [{"tagName": TAG, "isDraft": False, "isLatest": True}]
        self.assertEqual(self.publish(done, published="dmg"), 0, self.err)
        self.assertEqual(self.log, "")
        self.assertEqual(self.publish(done, published="other"), 1)
        self.assertEqual(self.publish(done), 1)                                   # 已公開但沒有檔案：交給人處理
        self.assertEqual(self.log, "")

    def test_prerelease(self):
        old = {"tagName": "v00.10.07", "isDraft": False, "isLatest": True}
        self.assertEqual(self.publish([old], pre="true"), 0, self.err)
        create, _, edit = self.log.splitlines()
        self.assertIn("--prerelease=true", create)
        self.assertTrue(edit.endswith("--draft=false --prerelease=true --latest=false"), edit)
        self.assertIn("測試版", self.out)
        self.assertEqual(self.publish([], pre="true"), 0)                          # 第一個 Release 也不能變成最新版
        self.assertTrue(self.log.strip().endswith("--prerelease=true --latest=false"))
        for v in (None, "", "false"):
            self.assertEqual(self.publish([old], pre=v), 0, self.err)
            create, _, edit = self.log.splitlines()
            self.assertIn("--prerelease=false", create)
            self.assertTrue(edit.endswith("--draft=false --prerelease=false --latest"), (v, edit))

    def test_prerelease_typo_stops(self):
        for v in ("True", "TRUE", "ture", "1", "yes", " true", "true ", "true\n", "false\ntrue"):
            self.assertEqual(self.publish([], pre=v), 1, repr(v))
            self.assertEqual(self.log, "")
            self.assertIn("NOTARIZE_PRERELEASE", self.err)

    def test_prerelease_does_not_convert_published(self):
        done = {"tagName": TAG, "isDraft": False, "isLatest": False, "isPrerelease": True}
        self.assertEqual(self.publish([done], published="dmg", pre="true"), 0, self.err)
        self.assertEqual(self.publish([done], published="dmg"), 1)
        self.assertEqual(self.publish([dict(done, isPrerelease=False)], published="dmg", pre="true"), 1)
        self.assertEqual(self.log, "")

    def test_publish_refuses(self):
        self.assertEqual(self.publish([], sha="0" * 64), 1)
        self.assertEqual(self.log, "")
        self.assertNotEqual(self.publish(None), 0)                                # 查不到清單（網路或權限）不能當成沒發布過
        self.assertEqual(self.log, "")

    # ---- check_version.py
    def test_version(self):
        for short, build, rc in (("00.10.09", "00.10.09", 0), ("00.10.08", "00.10.09", 1), ("00.10.09", "1", 1)):
            p = os.path.join(self.dir, "Info.plist")
            with open(p, "wb") as f:
                plistlib.dump({"CFBundleShortVersionString": short, "CFBundleVersion": build}, f)
            r = subprocess.run(["python3", "-I", os.path.join(HERE, "check_version.py"), p, TAG], stderr=subprocess.PIPE)
            self.assertEqual(r.returncode, rc, (short, build))

    # ---- release_notes.sh
    def test_notes(self):
        repo = os.path.join(self.dir, "g")
        g = lambda *a: subprocess.run(["git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "tag.gpgsign=false",  # noqa: E731
                                       "-c", "commit.gpgsign=false"] + list(a), check=True, stdout=subprocess.PIPE)
        os.mkdir(repo)
        g("init", "-q")
        g("commit", "-q", "--allow-empty", "-m", "內部訊息")
        g("tag", "-a", TAG, "--cleanup=whitespace", "-F", self.write("m", "codenv 00.10.09\n\n## 重點\n- `$(id)` 新功能\n"))
        g("tag", "v00.10.08")
        self.assertEqual(self.run_("release_notes.sh", repo, TAG), 0, self.err)
        self.assertTrue(self.out.startswith("codenv 00.10.09\n\n## 重點\n- `$(id)` 新功能\n"), self.out)
        self.assertIn("2. 打開 codenv。這一版由協助發布的 Nanako0129 以 Apple Developer ID 簽章，並已通過 Apple 公證。"
                      "codenv 由 olilllioli287 開發與維護，使用問題請回報到這個 repo。\n", self.out)
        self.assertEqual(self.run_("release_notes.sh", repo, "v00.10.08"), 0)
        self.assertNotIn("內部訊息", self.out)

    def git(self, repo, *a):
        return subprocess.run(["git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "tag.gpgsign=false",
                               "-c", "commit.gpgsign=false"] + list(a), check=True, stdout=subprocess.PIPE, universal_newlines=True).stdout

    def test_notes_keep_lines(self):
        """標題下一行直接接清單、中間沒有空行：每一行都要原樣保留，不能併成一行。"""
        repo = os.path.join(self.dir, "g")
        os.mkdir(repo)
        self.git(repo, "init", "-q")
        self.git(repo, "commit", "-q", "--allow-empty", "-m", "x")
        for text in ("## 重點\n- 新功能 A\n- 修正 B\n", "第一行\n第二行\n\n  縮排\n\n\n- 100% 完成 %0a\n"):
            self.git(repo, "tag", "-f", "-a", TAG, "--cleanup=verbatim", "-F", self.write("m", text))
            self.assertEqual(self.run_("release_notes.sh", repo, TAG), 0, self.err)
            self.assertEqual(self.out.split("\n## 安裝\n")[0].rstrip("\n"), text.rstrip("\n"))

    def test_notes_drop_signature(self):
        """有簽名的標籤：簽名那一段不放進發布說明。"""
        repo = os.path.join(self.dir, "g")
        os.mkdir(repo)
        self.git(repo, "init", "-q")
        self.git(repo, "commit", "-q", "--allow-empty", "-m", "x")
        text = "重點\n- A\n-----BEGIN SSH SIGNATURE-----\nabc\n-----END SSH SIGNATURE-----\n"
        self.git(repo, "tag", "-a", TAG, "--cleanup=verbatim", "-F", self.write("m", text))
        self.assertEqual(self.run_("release_notes.sh", repo, TAG), 0, self.err)
        self.assertTrue(self.out.startswith("重點\n- A\n\n## 安裝"), self.out)

    # ---- release-public.sh
    @unittest.skipUnless(sys.platform == "darwin", "要用 macOS 的 PlistBuddy 與 hdiutil")
    def test_release_public(self):
        repo = os.path.join(self.dir, "pub")
        os.mkdir(repo)
        shutil.copy(os.path.join(HERE, "..", "..", "release-public.sh"), repo)
        with open(os.path.join(repo, "Info.plist"), "wb") as f:
            plistlib.dump({"CFBundleShortVersionString": "00.10.09"}, f)
        self.write("pub/.gitignore", "dist/\n")
        self.write("pub/build.sh", '#!/bin/bash\nset -e\nB="$APP/Contents/Resources/bin"; mkdir -p "$B"\n'
                   'for t in codenv-todo codenv-browser memory-check compact-guard.py; do echo x > "$B/$t"; chmod +x "$B/$t"; done\n', 0o755)
        self.git(repo, "init", "-q")
        self.git(repo, "add", "-A")
        self.git(repo, "commit", "-q", "-m", "x")
        self.env.update(GIT_CONFIG_COUNT="2", GIT_CONFIG_KEY_0="user.name", GIT_CONFIG_VALUE_0="t", GIT_CONFIG_KEY_1="user.email", GIT_CONFIG_VALUE_1="t@example.com")
        script = os.path.join(repo, "release-public.sh")

        # 不加 --tag：只做本機測試用的 dmg。推 v* 標籤會送出簽章請求，所以不打標籤、也不印推送或發布指令
        self.assertEqual(self.run_(script), 0, self.err)
        self.assertTrue(os.path.exists(os.path.join(repo, "dist", "codenv-00.10.09.dmg")))
        self.assertEqual(self.git(repo, "tag", "-l"), "")
        self.assertNotIn("git push", self.out)
        self.assertNotIn("gh release", self.out)
        # 舊用法（第一個參數是說明文字）：停下來，不當成別的意思
        self.assertNotEqual(self.run_(script, "這版的說明"), 0)
        self.assertEqual(self.git(repo, "tag", "-l"), "")

        # --tag：說明檔原樣進標籤，再原樣出現在發布說明
        notes = "## 重點\n- 新功能 A\n- 修正 B\n"
        self.assertEqual(self.run_(script, "--tag", self.write("n.md", notes)), 0, self.err)
        self.assertIn('git push origin main "%s"' % TAG, self.out)
        self.assertEqual(self.run_("release_notes.sh", repo, TAG), 0, self.err)
        self.assertTrue(self.out.startswith(notes), self.out)


if __name__ == "__main__":
    unittest.main()
