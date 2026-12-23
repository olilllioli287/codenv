#!/usr/bin/env python3
"""沙盒聊天室的對話不能從指令列交給沙盒外的模型（全程用暫存資料夾與假模型）。
1. codenv-todo search：聊天室裡的 AI 搜不到沙盒聊天室；App 右欄的搜尋照舊搜得到。
2. handoff-prep：不讀沙盒聊天室的紀錄、不叫摘要模型。
3. 關掉沙盒、換對話編號、刪除、紀錄改名或備份之後都還認得（App 的沙盒名冊 sandbox-chats.json）；分不出來就停。
"""
import json, os, pathlib, subprocess, sys, tempfile, unittest

HERE = os.path.dirname(os.path.realpath(__file__))
SECRET = "機密內容 marmaladezz"
OPEN, BOX = "AAAAAAAA-0000-0000-0000-000000000001", "BBBBBBBB-0000-0000-0000-000000000002"
OPEN_SESSION, BOX_SESSION = "11111111-2222-3333-4444-555555555555", "66666666-7777-8888-9999-000000000000"
OTHER_SESSION = "77777777-7777-8888-9999-000000000000"


class Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="sandbox-content-")
        self.addCleanup(tmp.cleanup)
        self.dir = os.path.realpath(tmp.name)
        self.state, home = os.path.join(self.dir, "state"), os.path.join(self.dir, "home")
        self.home, self.projects = home, os.path.join(home, "projects", "-tmp-demo")
        os.makedirs(self.projects); os.makedirs(self.state)
        self.files = {}
        self.chat(OPEN_SESSION, "一般內容 marmaladezz")
        self.chat(BOX_SESSION, SECRET)
        self.register({BOX: [BOX_SESSION]})
        self.save({"conversations": [{"id": OPEN, "claudeSession": OPEN_SESSION, "title": "一般"},
                                     {"id": BOX, "claudeSession": BOX_SESSION, "title": "沙盒", "sandbox": True}]})
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("CODENV_")}
        self.env.update(CODENV_STATE_DIR=self.state, CODENV_CLAUDE_HOME=home, CODENV_COLLAB_FILE=os.path.join(self.state, "collab.json"))

    def chat(self, session, text, name=None):
        path = self.files[name or session] = os.path.join(self.projects, name or session + ".jsonl")
        with open(path, "w", encoding="utf-8") as f:
            f.write(json.dumps({"type": "user", "sessionId": session, "timestamp": "2026-12-22T01:00:00.000Z", "message": {"role": "user", "content": text}}, ensure_ascii=False) + "\n")
        return path

    def register(self, chats, directory=None):
        path = os.path.join(directory or self.state, "sandbox-chats.json")
        if chats is None:
            return os.remove(path)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(chats if isinstance(chats, str) else json.dumps({"version": 1, "chats": {c: {"sessions": s, "drafts": []} for c, s in chats.items()}}))

    def forget_box(self):
        """使用者把沙盒聊天室刪掉：清單上沒有了，紀錄檔和名冊還在"""
        self.save({"conversations": [{"id": OPEN, "claudeSession": OPEN_SESSION, "title": "一般"}]})

    def save(self, state):
        with open(os.path.join(self.state, "state.json"), "w", encoding="utf-8") as f:
            f.write(state if isinstance(state, str) else json.dumps(state))

    def run_tool(self, name, *args, **env):
        return subprocess.run([sys.executable, os.path.join(HERE, name), *args], env=dict(self.env, **env), capture_output=True, text=True)


class Search(Base):
    def search(self, *args, **env):
        return self.run_tool("codenv-todo", "search", "marmaladezz", *args, **env)

    def test_ai_in_a_chat_does_not_see_sandbox_chats(self):
        for args in ((), ("--json",), ("--context", "1"), ("--chat", "沙盒"), ("--conv", BOX), ("--conv", BOX, "--json")):
            r = self.search(*args, CODENV_CONVERSATION=OPEN)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("機密內容", r.stdout, args)

    def test_normal_chats_are_still_found_and_skip_is_stated(self):
        r = self.search(CODENV_CONVERSATION=OPEN)
        self.assertIn("一般內容", r.stdout)
        self.assertIn("1 個沙盒聊天室沒有搜", r.stdout)
        o = json.loads(self.search("--json", CODENV_CONVERSATION=OPEN).stdout)
        self.assertEqual([h["conv"] for h in o["hits"]], [OPEN])
        self.assertEqual(o["sandbox_skipped"], 1)

    def test_plain_terminal_also_skips(self):
        """沒有 CODENV_CONVERSATION 的可能是 iTerm 裡的 AI，分不出來就不給"""
        self.assertNotIn("機密內容", self.search().stdout)

    def test_app_sidebar_still_searches_sandbox_chats(self):
        o = json.loads(self.search("--json", "--with-sandbox", "--conv", OPEN + "," + BOX).stdout)
        self.assertEqual({h["conv"] for h in o["hits"]}, {OPEN, BOX})

    def test_ai_cannot_use_the_app_flag(self):
        r = self.search("--with-sandbox", CODENV_CONVERSATION=OPEN)
        self.assertNotEqual(r.returncode, 0)
        self.assertNotIn("機密內容", r.stdout)

    def hidden(self, *args, **env):
        r = self.search(*args, CODENV_CONVERSATION=OPEN, **env)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("一般內容", r.stdout)
        self.assertNotIn("機密內容", r.stdout)

    def test_unusable_lists_stop_instead_of_guessing(self):
        state, register = os.path.join(self.state, "state.json"), os.path.join(self.state, "sandbox-chats.json")
        for path in (state, register, os.path.join(self.state, "vocab-state.json")):
            original = pathlib.Path(path).read_text(encoding="utf-8") if os.path.exists(path) else None
            for broken in ("{壞掉", "", "[]", '{"version": 2, "conversations": 3}', None):
                if broken is None and original is None:
                    continue
                if broken is None: os.remove(path)
                else:
                    with open(path, "w", encoding="utf-8") as f: f.write(broken)
                r = self.search(CODENV_CONVERSATION=OPEN)
                self.assertNotEqual(r.returncode, 0, (path, broken))
                self.assertNotIn("機密內容", r.stdout)
            if original is None: os.remove(path)
            else:
                with open(path, "w", encoding="utf-8") as f: f.write(original)
        self.hidden()

    def test_still_hidden_after_delete_new_session_or_rename(self):
        self.chat(OTHER_SESSION, SECRET + " 續聊")
        self.chat(BOX_SESSION, SECRET + " 改名", name="備份 複本.jsonl")
        self.register({BOX.lower(): [BOX_SESSION, OTHER_SESSION]})
        self.forget_box()
        self.hidden()
        self.assertEqual(json.loads(self.search("--json").stdout)["sandbox_skipped"], 1)

    def test_vocab_list_counts_too(self):
        with open(os.path.join(self.state, "vocab-state.json"), "w") as f:
            json.dump({"conversations": [{"id": BOX, "claudeSession": BOX_SESSION, "sandbox": True}]}, f)
        self.forget_box(); self.register({})
        self.hidden()

    def test_flag_turned_on_after_indexing(self):
        self.register({})
        self.save({"conversations": [{"id": OPEN, "claudeSession": OPEN_SESSION}, {"id": BOX, "claudeSession": BOX_SESSION}]})
        self.assertIn("機密內容", self.search().stdout)
        self.register({BOX: [BOX_SESSION]})
        self.hidden("--no-update")

    def test_missing_ids_do_not_hide_everything(self):
        self.note({"cccccccc": "別家.md"}, 別家="別家內容")
        for session in ("", None):
            self.save({"conversations": [{"id": OPEN, "claudeSession": OPEN_SESSION}, {"id": BOX, "claudeSession": session, "sandbox": True}]})
            self.hidden()
            self.assertIn("別家內容", self.search().stdout)

    def note(self, index, **files):
        """別家引擎的紀錄；index＝聊天室 → 檔名，None＝沒有對照表"""
        folder = os.path.join(self.state, "transcripts"); os.makedirs(folder, exist_ok=True)
        for name, text in files.items():
            with open(os.path.join(folder, name + ".md"), "w", encoding="utf-8") as f:
                f.write("# %s\n\n## 2026-10-25 14:29｜使用者\n\n%s marmaladezz\n" % (name, text))
        path = os.path.join(folder, ".index.json")
        if index is None: return os.path.exists(path) and os.remove(path)
        with open(path, "w", encoding="utf-8") as f: f.write(index if isinstance(index, str) else json.dumps(index, ensure_ascii=False))

    def test_other_engine_records_of_sandbox_chats(self):
        """transcripts/*.md 沒有對話編號，只能靠對照表：同名、編碼不同、對照表壞掉，都不能漏"""
        import unicodedata
        files = dict(一般="別家內容", 共用が="機密內容")
        shared = [(BOX.lower(), "共用が.md"), (OPEN.lower(), "共用が.md")]
        normal = [("cccccccc", "一般.md")]
        for table in (shared + normal, shared[::-1] + normal, [(BOX, unicodedata.normalize("NFD", "共用が.md"))] + normal):
            self.note(dict(table), **files)
            for _ in range(2):
                r = self.search()
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertNotIn("機密內容", r.stdout, table)
                self.assertIn("別家內容", r.stdout)
            self.assertNotIn("機密內容", self.search("--no-update").stdout)
            self.assertIn("機密內容", self.search("--with-sandbox").stdout, "使用者自己找得到")
        for table in (None, "{壞掉", '{"%s": 3}' % BOX):
            self.note(table)
            o = json.loads(self.search("--json").stdout)
            self.assertEqual(([h["conv"] for h in o["hits"]], o["unknown_skipped"]), ([OPEN], 2), "認不出是誰的不列，並寫明幾份")
        self.register({}); self.save({"conversations": [{"id": OPEN, "claudeSession": OPEN_SESSION}]})
        self.assertIn("別家內容", self.search().stdout, "沒有任何沙盒聊天室：是誰的都沒差")

    def test_new_session_of_a_registered_chat(self):
        """名冊有這間、還沒記到新的對話編號（或反過來）：清單對得上就算"""
        self.save({"conversations": [{"id": OPEN, "claudeSession": OPEN_SESSION}, {"id": BOX, "claudeSession": OTHER_SESSION}]})
        self.chat(OTHER_SESSION, SECRET + " 續聊")
        self.hidden()

    def test_backup_register_takes_over(self):
        main = os.path.join(self.state, "sandbox-chats.json")
        self.forget_box()
        os.rename(main, main + ".bak")
        self.hidden()
        with open(main, "w") as f: f.write("{壞掉")
        self.hidden()
        self.register({})       # 正本漏記、備份有：合起來看
        self.hidden()
        os.remove(main); os.remove(main + ".bak")
        real = os.path.join(self.dir, "elsewhere.json")
        with open(real, "w") as f: f.write('{"version": 1, "chats": {}}')
        os.symlink(real, main)
        self.assertNotEqual(self.search().returncode, 0, "名冊被換成捷徑：不跟")

    def editions(self, tool, home):
        env = {k: v for k, v in self.env.items() if k not in ("CODENV_STATE_DIR", "CODENV_COLLAB_FILE")}
        return subprocess.run([sys.executable, tool, "search", "marmaladezz"], env=dict(env, HOME=home), capture_output=True, text=True)

    def test_both_editions_are_read_even_after_public_export(self):
        """公版與開發版共用 ~/.claude/projects：兩邊的沙盒聊天室都要認得。匯出公版時會改寫腳本裡的資料夾路徑"""
        private = os.path.join(HERE, "codenv-todo")
        public = os.path.join(self.dir, "codenv-todo")
        pathlib.Path(public).write_text(pathlib.Path(private).read_text(encoding="utf-8"), encoding="utf-8")
        export = os.path.join(HERE, "export-public.sh")
        if os.path.exists(export):      # 公版沒有這支
            rules = [l for l in pathlib.Path(export).read_text(encoding="utf-8").splitlines() if l.startswith('find "$OUT/scripts" -type f -exec sed')]
            self.assertEqual(len(rules), 1, "匯出腳本改了：這題要跟著改")
            rule = rules[0].split("sed -i '' '")[1].split("'")[0]
            subprocess.run(["sed", "-i", "", rule, public], check=True)
            self.assertNotIn("Application Support/codenv", pathlib.Path(public).read_text(encoding="utf-8"), "前提：路徑真的換了")
        for own, other, tool in (("AI 工作台", "codenv", private), ("codenv", "AI 工作台", public)):
            home = os.path.join(self.dir, "both-" + other); support = os.path.join(home, "Library", "Application Support")
            for name, rows in ((own, [{"id": OPEN, "claudeSession": OPEN_SESSION}]), (other, [])):
                os.makedirs(os.path.join(support, name))
                with open(os.path.join(support, name, "state.json"), "w") as f: json.dump({"conversations": rows}, f)
            self.register({}, os.path.join(support, own))
            r = self.editions(tool, home)
            self.assertNotEqual(r.returncode, 0, "另一版有聊天室、沒有名冊：分不出來")
            self.assertIn(other, r.stderr)
            self.register({BOX: [BOX_SESSION]}, os.path.join(support, other))
            r = self.editions(tool, home)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("一般內容", r.stdout)
            self.assertNotIn("機密內容", r.stdout, other)
            os.remove(os.path.join(support, own, "sandbox-chats.json"))
            self.assertNotEqual(self.editions(tool, home).returncode, 0, "自己這版的名冊不見了")

    def test_fresh_install_and_leftover_folders(self):
        """剛裝好（只有空的名冊）、另一版只剩空資料夾：照常可用。有存檔痕跡卻沒有 state.json：停"""
        home = os.path.join(self.dir, "new"); support = os.path.join(home, "Library", "Application Support")
        self.register({}, os.path.join(support, "AI 工作台"))
        os.makedirs(os.path.join(support, "codenv", "transcripts"))
        tool = os.path.join(HERE, "codenv-todo")
        for _ in range(2):
            r = self.editions(tool, home)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("一般內容", r.stdout)
        self.register({BOX: [BOX_SESSION]}, os.path.join(support, "AI 工作台"))
        self.assertNotEqual(self.editions(tool, home).returncode, 0, "有沙盒聊天室、清單不見了")
        self.register({}, os.path.join(support, "AI 工作台"))
        with open(os.path.join(support, "AI 工作台", "state.json.bak"), "w") as f: f.write("{}")
        self.assertNotEqual(self.editions(tool, home).returncode, 0)

    def test_which_folder_is_read(self):
        """只改看板位置時，沙盒聊天室的清單仍在預設資料夾；開發版與公版都要看"""
        elsewhere = os.path.join(self.dir, "elsewhere"); os.makedirs(elsewhere)
        for name in ("AI 工作台", "codenv"):
            home = os.path.join(self.dir, "user-" + name)
            support = os.path.join(home, "Library", "Application Support", name)
            os.makedirs(os.path.dirname(support)); os.rename(self.state, support)
            env = dict(HOME=home, CODENV_COLLAB_FILE=os.path.join(elsewhere, "collab.json"), CODENV_STATE_DIR="")
            r = self.search(**env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("一般內容", r.stdout)
            self.assertNotIn("機密內容", r.stdout, name)
            os.rename(support, self.state)

    def test_computer_without_codenv_still_works(self):
        home = os.path.join(self.dir, "fresh"); os.makedirs(home)
        for env in (dict(HOME=home, CODENV_STATE_DIR="", CODENV_COLLAB_FILE=""),
                    dict(HOME=home, CODENV_STATE_DIR="", CODENV_COLLAB_FILE=os.path.join(home, "board", "collab.json"))):
            for _ in range(2):      # 第二次時資料夾裡已經有搜尋自己建的索引
                r = self.search(**env)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertIn("一般內容", r.stdout)
        os.makedirs(os.path.join(self.dir, "empty"))
        self.assertNotEqual(self.search(CODENV_STATE_DIR=os.path.join(self.dir, "empty")).returncode, 0, "指定的資料夾裡什麼都沒有：不猜")


class HandoffPrep(Base):
    def setUp(self):
        super().setUp()
        self.seen = os.path.join(self.dir, "model-args")
        fake = os.path.join(self.dir, "fake-agy")
        with open(fake, "w", encoding="utf-8") as f:
            f.write("#!/bin/sh\nprintf '%%s' \"$*\" > '%s'\nprintf '摘要%%.0s' $(seq 1 200)\n" % self.seen)
        os.chmod(fake, 0o755)
        self.env["CODENV_TEST_AGY_BIN"] = fake

    def prep(self, conv, session, **env):
        return self.run_tool("handoff-prep", conv, "--transcript", self.files[session], **env)

    def refused(self, *args):
        r = self.prep(*args)
        self.assertNotEqual(r.returncode, 0, args)
        self.assertFalse(os.path.exists(self.seen), args)
        return r.stderr

    def test_sandbox_chat_never_reaches_the_model(self):
        # 用聊天室編號、編號開頭、對話編號、或故意給別人的編號，都要認得出是沙盒的紀錄
        for conv in (BOX, BOX[:8].lower(), BOX_SESSION, OPEN):
            r = self.prep(conv, BOX_SESSION)
            self.assertFalse(os.path.exists(self.seen), conv)
            self.assertNotEqual(r.returncode, 0, conv)
            self.assertIn("沙盒聊天室", r.stderr)

    def test_normal_chat_still_works(self):
        r = self.prep(OPEN, OPEN_SESSION)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(os.path.exists(self.seen))

    def test_id_alone_is_enough(self):
        """紀錄檔看不出來時，光憑聊天室編號也要擋"""
        for conv in (BOX, BOX[:8].lower(), BOX_SESSION):
            self.assertIn("沙盒聊天室", self.refused(conv, OPEN_SESSION))
        self.refused(BOX[:3], OPEN_SESSION)

    def test_renamed_backup_and_deleted_chats(self):
        for name in ("改過名.jsonl", BOX_SESSION + ".jsonl.bak", OPEN_SESSION + "-複本.jsonl"):
            self.chat(BOX_SESSION, SECRET, name=name)
            self.assertIn("沙盒聊天室", self.refused(OPEN, name))
        self.forget_box()
        for name in ("改過名.jsonl", BOX_SESSION):
            self.assertIn("沙盒聊天室", self.refused(OPEN, name))

    def test_arguments_cannot_change_the_question(self):
        """編號那一格寫什麼都只是編號，不能變成旗標把檢查關掉，或把沙盒的檔吃掉"""
        for conv in ("--json", "--by", "--", "-h", "--help", "--transcript"):
            for wanted in (["--", conv], [conv]):
                r = self.run_tool("handoff-prep", "--transcript", self.files[BOX_SESSION], *wanted)
                self.assertFalse(os.path.exists(self.seen), wanted)
                self.assertTrue(r.returncode != 0 or "-h" in conv or "--h" in conv, wanted)
        box = self.files[BOX_SESSION]
        for args in ((OPEN, "--by", box), ("--by", box, OPEN), ("--json", box), ("--json", OPEN, "--", box), (OPEN, box), (box, "--json"),
                     ("--", OPEN, "--by", box), ("--", "--json", box), ("--", OPEN, "--json", box), ("--",), ("--json", "--"), ()):
            self.assertNotEqual(self.run_tool("codenv-todo", "sandbox-check", *args).returncode, 0, args)
        self.assertEqual(self.run_tool("codenv-todo", "sandbox-check", "--", OPEN, self.files[OPEN_SESSION]).returncode, 0)

    def test_disguised_transcripts(self):
        """放進草稿資料夾、換副檔名、取一般聊天室的檔名：都看內容"""
        for folder, name in (("memory-drafts", "隨便.md"), ("transcripts", "一般.md"), ("x", OPEN_SESSION + ".jsonl"), ("x", "a.txt")):
            os.makedirs(os.path.join(self.dir, folder), exist_ok=True)
            path = self.files[name] = os.path.join(self.dir, folder, name)
            with open(self.files[BOX_SESSION], "rb") as a, open(path, "wb") as b: b.write(a.read())
            self.assertIn("沙盒聊天室", self.refused(OPEN, name))
            checked = json.loads(self.run_tool("codenv-todo", "sandbox-check", "--json", "--", path).stdout)
            self.assertEqual(checked["results"][path]["verdict"], "sandbox", name)
        self.chat(OTHER_SESSION, "不在清單上", name="冒名"); os.rename(self.files["冒名"], self.files[OPEN_SESSION])
        self.refused(OPEN, OPEN_SESSION)
        note = self.files["草稿"] = os.path.join(self.dir, "memory-drafts", "真的草稿.md")
        with open(note, "w") as f: f.write("沒有編號")
        self.refused(OPEN, "草稿")

    def test_unidentifiable_transcript_is_refused(self):
        self.chat(OTHER_SESSION, "不在清單上")
        self.refused(OPEN, OTHER_SESSION)
        path = self.files["沒編號"] = os.path.join(self.projects, "沒編號.jsonl")
        with open(path, "w") as f: f.write('{"type":"user","message":{"content":"x"}}\n')
        self.refused(OPEN, "沒編號")

    def test_unusable_lists_stop(self):
        self.register(None)
        self.refused(OPEN, OPEN_SESSION)
        self.register("{壞掉")
        self.refused(OPEN, OPEN_SESSION)
        self.register({BOX: [BOX_SESSION]})
        self.save("{壞掉")
        self.refused(OPEN, OPEN_SESSION)
        os.remove(os.path.join(self.state, "state.json"))
        self.refused(OPEN, OPEN_SESSION)


class Check(Base):
    """codenv-todo sandbox-check：其他工具（每晚做夢）問的也是這裡"""
    def verdicts(self, *items):
        r = self.run_tool("codenv-todo", "sandbox-check", "--json", "--", *items)
        self.assertEqual(r.returncode, 0, r.stderr)
        return [json.loads(r.stdout)["results"][i]["verdict"] for i in items]

    def note(self, folder, name):
        os.makedirs(os.path.join(self.dir, folder), exist_ok=True)
        path = os.path.join(self.dir, folder, name)
        with open(path, "w", encoding="utf-8") as f: f.write("x")
        return path

    def test_conversations(self):
        self.chat(OTHER_SESSION, "不在清單上")
        self.assertEqual(self.verdicts(self.files[OPEN_SESSION], self.files[BOX_SESSION], self.files[OTHER_SESSION], OPEN, BOX), ["ok", "sandbox", "unlisted", "ok", "sandbox"])

    def test_other_engine_transcripts(self):
        a, b, c = (self.note("transcripts", n) for n in ("一般.md", "共用.md", "沒登記.md"))
        def index(value):
            with open(os.path.join(self.dir, "transcripts", ".index.json"), "w", encoding="utf-8") as f: json.dump(value, f, ensure_ascii=False)
        # 同一個檔名對到兩間：不管順序，有一間是沙盒就算
        for order in ((BOX, OPEN), (OPEN, BOX)):
            index(dict([(OPEN.lower(), "一般.md")] + [(o, "共用.md") for o in order]))
            self.assertEqual(self.verdicts(a, b, c), ["ok", "sandbox", "unknown"])
        index({OPEN: 3})
        self.assertEqual(self.verdicts(a, self.files[OPEN_SESSION]), ["unknown", "ok"], "對照表壞掉只影響那幾份")
        os.remove(os.path.join(self.dir, "transcripts", ".index.json"))
        self.assertEqual(self.verdicts(a), ["unknown"])
        self.forget_box(); self.register({})
        self.assertEqual(self.verdicts(a, b, c), ["ok"] * 3, "沒有任何沙盒聊天室，是誰的都沒差")

    def test_quoted_sessions_do_not_clear_a_sandbox_note(self):
        """沙盒聊天室寫的草稿、紀錄裡引用了別間的對話編號（或隨便一個）：檔名對得上沙盒就是沙盒"""
        def quoting(folder, name, *ids):
            path = self.note(folder, name)
            with open(path, "w", encoding="utf-8") as f: f.write("機密\n" + "".join(json.dumps({"sessionId": i}) + "\n" for i in ids))
            return path
        self.register(json.dumps({"version": 1, "chats": {BOX: {"sessions": [BOX_SESSION], "drafts": ["密室"]}}}))
        for ids in (["abc"], [OPEN_SESSION], [OTHER_SESSION, OPEN_SESSION]):
            box, plain, note, lost = (quoting(*where, *ids) for where in (("memory-drafts", "密室.md"), ("memory-drafts", "別間.md"), ("transcripts", "沙盒.md"), ("transcripts", "沒登記.md")))
            with open(os.path.join(self.dir, "transcripts", ".index.json"), "w", encoding="utf-8") as f: json.dump({BOX: "沙盒.md"}, f, ensure_ascii=False)
            self.assertEqual(self.verdicts(box, plain, note, lost), ["sandbox", "ok" if OPEN_SESSION in ids else "unlisted", "sandbox", "unknown"], ids)
        self.assertEqual(self.verdicts(quoting("memory-drafts", "別間.md", BOX_SESSION)), ["sandbox"], "檔名看不出來、內容是沙盒的")

    def test_bare_file_names_are_files(self):
        """只有完整的編號才當編號；不帶資料夾的檔名、不存在的檔都不能變成「沒聽過的編號」"""
        def ask(*items, flags=("--json",)):
            return subprocess.run([sys.executable, os.path.join(HERE, "codenv-todo"), "sandbox-check", *flags, "--", *items], env=self.env, cwd=self.projects, capture_output=True, text=True)
        names = [BOX_SESSION + ".jsonl", OPEN_SESSION + ".jsonl", "不存在.jsonl", BOX[:8], BOX_SESSION, OPEN.lower(), OTHER_SESSION]
        found = json.loads(ask(*names).stdout)["results"]
        self.assertEqual([found[n]["verdict"] for n in names], ["sandbox", "ok", "unknown", "unknown", "sandbox", "ok", "unlisted"])
        self.assertNotEqual(ask(BOX_SESSION + ".jsonl", flags=()).returncode, 0)
        self.assertEqual(ask(OPEN, OPEN_SESSION + ".jsonl", flags=()).returncode, 0)

    def test_memory_drafts(self):
        import unicodedata
        self.register(json.dumps({"version": 1, "chats": {BOX: {"sessions": [BOX_SESSION], "drafts": ["密室が"]}}}))
        self.assertEqual(self.verdicts(self.note("memory-drafts", unicodedata.normalize("NFD", "密室が.md")), self.note("memory-drafts", "別間.md")), ["sandbox", "ok"])
        self.register({})
        self.assertEqual(self.verdicts(self.note("memory-drafts", "別間.md")), ["unknown"], "清單有沙盒、名冊沒記：不知道它的草稿叫什麼")


if __name__ == "__main__":
    unittest.main(verbosity=1)
