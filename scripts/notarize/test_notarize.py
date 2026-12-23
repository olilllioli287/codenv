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
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
TAG, SHA = "v00.10.09", "a" * 40
# 假的 gh：把 Release 清單放在 rel.json，會改動的指令記進 log。GH_FAIL 是要失敗的指令開頭，例如「release view」
GH = r'''#!/bin/bash
cd "$FAKE"
Q="."; DIR=""
for ((i=1;i<=$#;i++)); do j=$((i+1)); case "${!i}" in --jq) Q="${!j}" ;; --dir) DIR="${!j}" ;; esac; done
if [ -n "${GH_FAIL-}" ] && [[ "$1 $2" == "$GH_FAIL"* ]]; then echo "假的 gh：失敗" >&2; exit 1; fi
case "$1 $2" in
  "release list") [ -f rel.json ] || exit 1; cat rel.json ;;
  "release view") A='[]'; [ ! -s published.dmg ] || A='[{"name":"codenv-00.10.09.dmg"}]'; [ ! -s extra ] || A="$(jq --arg x "$(cat extra)" '. + [{name: $x}]' <<<"$A")"; echo "{\"assets\":$A}" | jq -r "$Q" ;;
  "release download") cp published.dmg "$DIR/codenv-00.10.09.dmg" ;;
  "release "*) echo "$*" >> log ;;
  "api "*) case "$2" in */zip) cat a.zip ;;
      */jobs*filter=latest*) jq '(.jobs | map(.run_attempt) | max) as $m | .jobs |= map(select(.run_attempt == $m))' jobs.json ;; */jobs*) cat jobs.json ;; */artifacts/*) cat art.json ;; *) cat run.json ;; esac ;;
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
        self.write("jobs.json", json.dumps({"jobs": self.jobs(*(jobs if isinstance(jobs, list) else [(jobs, "success")]))}))
        self.write("art.json", json.dumps(dict({"name": "signed-dmg", "workflow_run": {"id": 7}}, **(art or {}))))
        return self.run_("check_run.sh", "o/r", ids[0], ids[1], TAG, SHA)

    def jobs(self, *attempts, carried=False):
        """照 GitHub 實際的回傳排：每一次都列出全部工作、各有新編號。沒有重跑的工作也會列進新的那次，
        只是 started_at 還是舊的（carried）。實例：actions/runner 的 run 49822152930，只重跑了最後的 publish-image。"""
        out = []
        for i, (sign, callback) in enumerate(attempts):
            for k, (n, c) in enumerate((("request", "success"), ("build", "success"), ("inspect", "success"), ("sign", sign), ("callback", callback))):
                rerun = not carried or n == "callback"
                out.append({"id": 1000 * (i + 1) + k, "run_attempt": i + 1, "name": n, "status": "completed" if c else "in_progress", "conclusion": c,
                            "started_at": "2026-12-22T1%d:0%d:00Z" % (i if rerun else 0, k)})
        return out

    def test_check_run(self):
        self.assertEqual(self.check_run(), 0, self.err)
        for run in ({"path": ".github/workflows/selftest.yml"}, {"event": "push"}, {"head_branch": "x"}, {"display_title": "notarize v00.10.08 " + SHA},
                    {"head_repository": {"full_name": "evil/r"}}):
            self.assertEqual(self.check_run(run=run), 1, run)
        for j in ("skipped", "failure", None):
            self.assertEqual(self.check_run(jobs=j), 1, j)
        # 只重跑失敗的 callback：sign 沒有重跑，但會列在最新一次裡。呼叫我們的當下 callback 還在跑
        real = self.jobs(("success", "failure"), ("success", None), carried=True)
        self.assertEqual([j["started_at"] for j in real if j["name"] == "sign"], ["2026-12-22T10:03:00Z"] * 2)
        self.assertEqual(self.check_run(jobs=[("success", "failure"), ("success", None)]), 0, self.err)
        self.write("jobs.json", json.dumps({"jobs": real}))
        self.assertEqual(self.run_("check_run.sh", "o/r", "7", "8", TAG, SHA), 0, self.err)
        self.write("jobs.json", json.dumps({"jobs": [j for j in real if j["id"] != 2003]}))          # 最新一次沒列出 sign：停下，不拿舊的頂替
        self.assertEqual(self.run_("check_run.sh", "o/r", "7", "8", TAG, SHA), 1)
        # 整個重跑：以最新一次為準（簽章 repo 不准 sign 重跑，會是 skipped）
        for sign, rc in (("failure", 1), ("cancelled", 1), ("skipped", 1), (None, 1), ("success", 0)):
            self.assertEqual(self.check_run(jobs=[("success", "failure"), (sign, "skipped")]), rc, sign)
        self.assertEqual(self.check_run(jobs=[("failure", "skipped"), ("success", "success")]), 0)
        self.assertEqual(self.check_run(art={"name": "unsigned"}), 1)
        self.assertEqual(self.check_run(art={"workflow_run": {"id": 6}}), 1)
        self.assertEqual(self.check_run(ids=("7/../8", "8")), 1)
        for f in ("api repos/o/r/actions/runs/7", "api repos/o/r/actions/runs/7/jobs", "api repos/o/r/actions/artifacts"):
            self.env["GH_FAIL"] = f
            self.assertNotEqual(self.check_run(), 0, f)

    # ---- check_request.sh
    def test_check_request(self):
        repo = os.path.join(self.dir, "src")
        os.mkdir(repo)
        self.git(repo, "init", "-q", "-b", "main")
        commits = []
        for i in range(2):
            self.git(repo, "commit", "-q", "--allow-empty", "-m", str(i))
            commits.append(self.git(repo, "rev-parse", "HEAD").strip())
        a, b = commits
        self.git(repo, "checkout", "-q", "-b", "side")
        self.git(repo, "commit", "-q", "--allow-empty", "-m", "side")
        side = self.git(repo, "rev-parse", "HEAD").strip()
        self.git(repo, "tag", "-a", TAG, "-m", "x", b)
        self.git(repo, "tag", "v00.10.08", a)
        self.git(repo, "tag", "v00.10.10", side)
        self.env["SOURCE_URL"] = repo
        n = iter(range(99))
        check = lambda tag, sha: self.run_("check_request.sh", tag, sha, "%s/g%d" % (self.dir, next(n)))  # noqa: E731
        self.assertEqual(check(TAG, b), 0, self.err)
        self.assertEqual(check("v00.10.08", a), 0, self.err)                       # 沒有說明的標籤、比較舊的 commit
        self.assertEqual(check(TAG, a), 1)
        self.assertIn("現在指著", self.err)
        self.assertEqual(check("v00.10.10", side), 1)                             # commit 真的存在，但不在 main
        self.assertIn("不在 main", self.err)
        self.assertNotEqual(check("v00.10.11", b), 0)                             # 標籤不存在
        for tag, sha in (("v1", b), (TAG + "\n", b), (TAG + ";id", b), ("--upload-pack=x", b), (TAG, b[:39]), (TAG, "main"), (TAG, b.upper())):
            self.assertEqual(check(tag, sha), 1, (tag, sha))
        self.git(repo, "tag", "-f", "-a", TAG, "-m", "x", a)                      # 標籤被改指：原本的請求失效
        self.assertEqual(check(TAG, b), 1)
        self.assertEqual(self.run_("check_request.sh", TAG, a, repo), 1)          # 資料夾已經存在
        self.env["SOURCE_URL"] = repo + "-none"
        self.assertNotEqual(check(TAG, a), 0)                                     # 連不到主 repo

    # ---- fetch_artifact.sh
    def test_fetch_artifact(self):
        good, out = hashlib.sha256(b"data").hexdigest(), os.path.join(self.dir, "got")

        def fetch(names, want=good, aid="5", name="a.dmg"):
            with zipfile.ZipFile(self.dir + "/a.zip", "w") as z:
                for x in names:
                    z.writestr(x, b"data")
            return self.run_("fetch_artifact.sh", "o/r", aid, name, out, want)

        for want in (good, ""):
            self.assertEqual(fetch(["a.dmg"], want), 0, self.err)
            self.assertEqual(self.out.strip(), good)
            os.remove(out)
        for bad in ((["a.dmg"], "0" * 64), (["a.dmg", "x"],), (["../a.dmg"],), (["b.dmg"],), ([],), (["a.dmg"], "zz"), (["a.dmg"], good, "5/../6"),
                    (["a.dmg"], good, "5", "../a.dmg")):
            self.assertNotEqual(fetch(*bad), 0, bad)
            self.assertFalse(os.path.exists(out), bad)
        self.env["GH_FAIL"] = "api"
        self.assertNotEqual(fetch(["a.dmg"]), 0)
        self.assertFalse(os.path.exists(out))

    # ---- publish_release.sh
    def publish(self, rel, sha=None, published=None, pre=None, tag=TAG, extra=""):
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
        self.write("extra", extra)
        rc = self.run_("publish_release.sh", tag, dmg, sha or hashlib.sha256(b"dmg").hexdigest(), self.write("notes.md", "n"))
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
        self.assertIn("--title codenv 00.10.09 --notes-file %s/notes.md" % self.dir, self.log)   # 草稿原本的標題與說明不能沿用
        self.assertEqual(self.publish(draft, published="other"), 1)               # 草稿裡是別的檔案：不蓋
        self.assertEqual(self.log, "")

    def test_publish_draft_with_other_files(self):
        """草稿裡有沒驗過的檔案：不公開，也不動它。"""
        draft = [{"tagName": TAG, "isDraft": True, "isLatest": False}]
        for x in ("codenv-00.10.08.dmg", "codenv-00.10.09.dmg.zip", "測試 包.dmg"):
            for published in ("dmg", None):
                self.assertEqual(self.publish(draft, published=published, extra=x), 1, x)
                self.assertIn(x, self.err)
                self.assertEqual(self.log, "")

    def test_publish_gh_fails(self):
        """查詢或下載失敗，不能當成「還沒有檔案」繼續上傳或公開。"""
        draft = [{"tagName": TAG, "isDraft": True, "isLatest": False}]
        for f in ("release list", "release view", "release download"):
            self.env["GH_FAIL"] = f
            for rel in (draft, [dict(draft[0], isDraft=False)]):
                self.assertNotEqual(self.publish(rel, published="dmg"), 0, f)
                self.assertEqual(self.log, "", f)
        self.env["GH_FAIL"] = "release upload"                                    # 檔案沒傳成功就不公開
        for rel in ([], draft):
            self.assertNotEqual(self.publish(rel), 0)
            self.assertNotIn("release edit", self.log)

    def test_publish_bad_arguments(self):
        for tag in ("00.10.09", "v00.10.9", "v00.10.0*", 'v00.10.09"', TAG + "\n"):
            self.assertEqual(self.publish([], tag=tag), 1, tag)
            self.assertIn("標籤格式", self.err)
            self.assertEqual(self.log, "")
        for sha in ("x", "A" * 64, "0" * 63):
            self.assertEqual(self.publish([], sha=sha), 1, sha)
            self.assertIn("SHA-256 格式", self.err)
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

    # ---- verify_signed.sh：系統指令都用假的，只測「哪些檔案、哪些架構有沒有查到」
    @unittest.skipUnless(sys.platform == "darwin", "要用 macOS 的 plutil")
    def test_verify_signed(self):
        ok = {"com.apple.security.automation.apple-events": True}
        fake = lambda n, body: self.write("bin/" + n, "#!/bin/bash\n" + body, 0o755)  # noqa: E731
        fake("spctl", "echo 'source=Notarized Developer ID' >&2\n")
        fake("xcrun", "exit 0\n")
        fake("hdiutil", '[ "$1" = attach ] || exit 0\nwhile [ "$1" != -mountpoint ]; do shift; done\ncp -R "$FAKE/vol/" "$2"\n')
        fake("lipo", 'cat "$FAKE/meta/$(basename "$2")/archs"\n')
        fake("codesign", 'F="${!#}"; M="$FAKE/meta/$(basename "$F")"; [ -d "$M" ] || M="$FAKE/meta/Workbench"\n'
             'case " $* " in\n'
             '  *" --entitlements "*) [ ! -e "$M/ents-fail" ] || exit 1; A="$(cut -d" " -f1 "$M/archs")"; while [ $# -gt 0 ]; do [ "$1" != -a ] || A="$2"; shift; done; cat "$M/ents-$A" ;;\n'
             '  *" --verbose=4 "*) printf "CodeDirectory v=1 flags=0x10000(runtime)\\nTimestamp=now\\n" >&2 ;;\n'
             '  *) [ ! -e "$M/bad-slice" ] || [[ " $* " != *" --all-architectures "* ]] ;;\n'
             'esac\n')
        app = "vol/codenv.app/Contents/"

        def check(helper=None, main=ok, mark=None):
            for d in ("vol", "meta"):
                shutil.rmtree(os.path.join(self.dir, d), ignore_errors=True)
            for name, ents in (("Workbench", {"arm64": main}), ("helper", helper)):
                if ents is None:
                    continue
                with open(self.write(app + ("MacOS/" if name == "Workbench" else "Resources/") + name, ""), "wb") as f:
                    f.write(bytes.fromhex("cffaedfe" if len(ents) == 1 else "cafebabe"))
                self.write("meta/%s/archs" % name, " ".join(ents))
                for arch, e in ents.items():
                    self.write("meta/%s/ents-%s" % (name, arch), plistlib.dumps(e).decode() if e else "")
            if mark:
                self.write("meta/" + mark, "")
            with open(self.write(app + "Info.plist", ""), "wb") as f:
                plistlib.dump({"CFBundleIdentifier": "a.b", "CFBundleShortVersionString": "1", "CFBundleVersion": "1", "CFBundleExecutable": "Workbench"}, f)
            os.symlink("/Applications", self.dir + "/vol/Applications")
            return self.run_("verify_signed.sh", self.dir + "/x.dmg", "1", "a.b", "ABCDE12345", "arm64", ",".join(ok))

        lib = "com.apple.security.cs.disable-library-validation"
        self.assertEqual(check(), 0, self.err)
        self.assertEqual(check(main={}), 0, self.err)
        self.assertEqual(check(helper={"arm64": ok}), 0, self.err)
        self.assertEqual(check(helper={"x86_64": {}, "arm64": {}}), 0, self.err)
        self.assertEqual(check(main={lib: True}), 1)
        self.assertEqual(check(helper={"arm64": {lib: True}}), 1)                  # 內含的執行檔多了權限
        self.assertIn(lib, self.err)
        self.assertIn("Contents/Resources/helper", self.err)
        self.assertEqual(check(helper={"x86_64": {lib: True}, "arm64": {}}), 1)    # 只藏在其中一個架構
        self.assertEqual(check(helper={"x86_64": {}, "arm64": {}}, mark="helper/bad-slice"), 1)   # 其中一個架構的簽章壞掉
        self.assertIn("內含的執行檔簽章不對", self.err)
        # codesign 讀不出來，不能當成「沒有 entitlement」
        self.assertEqual(check(helper={"arm64": {}}, mark="helper/ents-fail"), 1)
        self.assertIn("Contents/Resources/helper", self.err)
        self.assertEqual(check(mark="Workbench/ents-fail"), 1)
        # 名稱在允許清單裡，但值不是 true
        for v in (False, "true", 1, [True], {"a": True}):
            self.assertEqual(check(helper={"arm64": {list(ok)[0]: v}}), 1, v)
            self.assertIn("多出來的 entitlement", self.err)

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
        repo, remote = os.path.join(self.dir, "pub"), os.path.join(self.dir, "remote.git")
        os.mkdir(repo)
        shutil.copy(os.path.join(HERE, "..", "..", "release-public.sh"), repo)
        shutil.copytree(HERE, os.path.join(repo, "scripts", "notarize"), ignore=shutil.ignore_patterns("__pycache__"))

        def commit(short="00.10.09", build="00.10.09", push=True):
            with open(os.path.join(repo, "Info.plist"), "wb") as f:
                plistlib.dump({"CFBundleShortVersionString": short, "CFBundleVersion": build}, f)
            self.git(repo, "add", "-A")
            self.git(repo, "commit", "-q", "--allow-empty", "-m", "x")
            if push:
                self.git(repo, "push", "-q", "origin", "HEAD:main")

        self.write("pub/.gitignore", "dist/\n")
        self.write("pub/build.sh", '#!/bin/bash\nset -e\nB="$APP/Contents/Resources/bin"; mkdir -p "$B"\n'
                   'for t in codenv-todo codenv-browser memory-check compact-guard.py; do echo x > "$B/$t"; chmod +x "$B/$t"; done\n', 0o755)
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", remote], check=True)
        self.git(repo, "init", "-q", "-b", "main")
        self.git(repo, "remote", "add", "origin", remote)
        commit()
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

        # --tag 之前的檢查：標籤推上去就不能改，會被 GitHub 那邊擋下的情況都要先在本機擋住
        notes = "## 重點\n- 新功能 A\n- 修正 B\n"
        md = self.write("n.md", notes)

        def refused(why, *a):
            self.assertNotEqual(self.run_(script, *(a or ("--tag", md))), 0, why)
            self.assertIn(why, self.out + self.err)
            self.assertEqual(self.git(repo, "tag", "-l"), "", why)

        refused("用法", "--tag")
        refused("用法", "--tag", md, "多的")
        refused("用法", "--tag", self.dir)                                         # 資料夾
        refused("用法", "--tag", self.write("empty.md", ""))
        self.git(repo, "checkout", "-q", "-b", "side")
        refused("不在 main")
        self.git(repo, "checkout", "-q", "main")
        commit(push=False)
        refused("跟 GitHub 上的 main 不同")                                         # 還沒推
        self.git(repo, "push", "-q", "origin", "main")
        commit(build="00.10.08")
        refused("版本")                                                            # 兩個版本欄位不一致
        commit()
        self.git(repo, "remote", "set-url", "origin", remote + "-none")
        refused("查不到 GitHub 上的 main")
        self.git(repo, "remote", "set-url", "origin", remote)
        self.git(repo, "push", "-q", "origin", "HEAD:refs/tags/" + TAG)
        refused("GitHub 上已經有")                                                  # 本機沒有、遠端有同名標籤
        self.git(repo, "push", "-q", "origin", ":refs/tags/" + TAG)

        # --tag：說明檔原樣進標籤，再原樣出現在發布說明
        self.assertEqual(self.run_(script, "--tag", md), 0, self.err)
        self.assertIn('git push origin "refs/tags/%s"' % TAG, self.out)
        self.assertEqual(self.run_("release_notes.sh", repo, TAG), 0, self.err)
        self.assertTrue(self.out.startswith(notes), self.out)


if __name__ == "__main__":
    unittest.main()
