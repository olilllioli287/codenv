#!/usr/bin/env python3
"""codenv-todo 寫檔安全的回歸檢查（只用暫存資料夾）。
用法：python3 scripts/test-todo-data-safety.py [要測的 codenv-todo 路徑]
1. unattended ask 不能用縮水的看板換掉比較完整的 collab.json.bak。
2. handoff-pending.json 讀不懂或讀不到時，不能當成空的寫回去；要在建立新聊天室之前就停下來。
"""
import contextlib, fcntl, importlib.machinery, importlib.util, io, json, os, subprocess, sys, tempfile, threading, time, unittest
from unittest import mock

HERE = os.path.dirname(os.path.realpath(__file__))
TARGET = os.path.abspath(sys.argv.pop(1)) if len(sys.argv) > 1 and os.path.isfile(sys.argv[1]) else os.path.join(HERE, "codenv-todo")
sys.dont_write_bytecode = True


def load(directory):
    os.environ["CODENV_COLLAB_FILE"] = os.path.join(directory, "collab.json")
    os.environ["CODENV_STATE_DIR"] = directory
    os.environ.pop("CODENV_BROWSER_DIR", None)
    loader = importlib.machinery.SourceFileLoader("codenv_todo_under_test", TARGET)
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
    loader.exec_module(module)
    return module


def board(n):
    return {"items": [], "goals": [{"id": "g%d" % i, "title": "目標 %d" % i, "status": "active", "steps": []} for i in range(n)]}


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = os.path.realpath(self.tmp.name)
        self.todo = load(self.dir)

    def tearDown(self):
        self.tmp.cleanup()

    def path(self, name):
        return os.path.join(self.dir, name)

    def write(self, name, obj):
        with open(self.path(name), "w", encoding="utf-8") as f:
            f.write(obj if isinstance(obj, str) else json.dumps(obj, ensure_ascii=False))

    def read(self, name):
        with open(self.path(name), encoding="utf-8") as f:
            return f.read()


    def while_waiting(self, lock, write, change):
        """別人拿著 lock 時跑 write；確定它已經在等鎖了才做 change，再放開鎖。回傳 write 的結果（"寫了" 或錯誤訊息）"""
        holder, real, waiting, got = os.open(lock, os.O_CREAT | os.O_RDWR, 0o600), fcntl.flock, threading.Event(), []
        real(holder, fcntl.LOCK_EX)
        def flock(fd, how):
            if how & fcntl.LOCK_EX:
                waiting.set()       # 走到這裡，拿鎖之前的檢查都做完了
            return real(fd, how)
        def run():
            try:
                write()
                got.append("寫了")
            except (SystemExit, self.todo.CollabFileError) as e:
                got.append(str(e))
        t = threading.Thread(target=run)
        with mock.patch("fcntl.flock", flock):
            try:
                t.start()
                self.assertTrue(waiting.wait(10), "沒有去拿實際檔的鎖")
                self.assertEqual(got, [], "鎖在別人手上，要等")
                change()
            finally:
                os.close(holder)
                t.join(10)
        return got[0]


class LinkedBoard(Base):
    """看板檔本身是捷徑：改實際的檔，捷徑留著"""
    def setUp(self):
        super().setUp()
        os.makedirs(self.path("實際"))
        self.real = self.path("實際/board.json")
        self.write("實際/board.json", board(1))

    def link(self, to):
        if os.path.lexists(self.path("collab.json")):
            os.unlink(self.path("collab.json"))
        os.symlink(to, self.path("collab.json"))

    def add(self):
        self.todo.edit(lambda d: d["items"].append({"id": "n", "col": "locked", "text": "新的"}), whole=True)

    def test_link_is_kept_and_real_file_is_written(self):
        os.symlink("實際/board.json", self.path("中繼.json"))
        for n, to in enumerate([self.real, "實際/board.json", "中繼.json"], 1):
            self.link(to)
            self.add()
            self.assertEqual(os.readlink(self.path("collab.json")), to)
            self.assertFalse(os.path.islink(self.real))
            self.assertEqual(len(json.loads(self.read("實際/board.json"))["items"]), n, to)
        self.assertTrue(os.path.islink(self.path("中繼.json")))
        self.assertEqual([n for n in os.listdir(self.path("實際")) if n.endswith(".tmp")], [])

    def refused(self, why):
        before = sorted(os.listdir(self.dir)), sorted(os.listdir(self.path("實際"))), os.readlink(self.path("collab.json"))
        for action in (self.add, self.todo.load):       # 寫跟讀同一套檢查
            with self.assertRaises(self.todo.CollabFileError) as e:
                action()
            self.assertIn(why, str(e.exception))
        self.assertEqual((sorted(os.listdir(self.dir)), sorted(os.listdir(self.path("實際"))), os.readlink(self.path("collab.json"))), before, "什麼都不能多出來")

    def test_dangling_looping_or_folder_link_is_refused(self):
        self.link(self.path("實際/沒有這個.json"))
        self.refused("打不開")
        self.link("collab.json")
        self.refused("打不開")
        self.link(self.path("實際"))
        self.refused("不是一般檔案")
        os.mkfifo(self.path("管道"))
        self.link("管道")
        self.refused("不是一般檔案")

    def cli(self, *args):
        env = {k: v for k, v in os.environ.items() if not k.startswith("CODENV_")}
        env.update(CODENV_COLLAB_FILE=self.path("collab.json"), CODENV_STATE_DIR=self.dir)
        p = subprocess.run([sys.executable, TARGET, *args], env=env, capture_output=True, text=True, timeout=20)
        return p.returncode, p.stdout, p.stderr

    def test_reading_a_bad_link_says_why(self):
        """唯讀指令：不能當成空看板，也不能丟一大段 traceback"""
        for to in (self.path("實際/沒有這個.json"), "collab.json", self.path("實際")):
            self.link(to)
            for args in (("ls",), ("goal", "ls"), ("find", "ls"), ("next", "--by", "甲")):
                code, out, err = self.cli(*args)
                self.assertEqual((code, out), (1, ""), (to, args, err))
                self.assertIn("看板檔是捷徑", err, (to, args))
                self.assertNotIn("Traceback", err, (to, args))

    def test_reading_a_good_link_or_missing_board_still_works(self):
        self.assertEqual(self.cli("ls")[0], 0, "還沒有看板")
        self.link(self.real)
        self.add()
        code, out, err = self.cli("ls")
        self.assertEqual(code, 0, err)
        self.assertIn("新的", out)
        self.assertIn("目標 0", self.cli("goal", "ls")[1])

    def test_file_owned_by_someone_else_is_refused(self):
        self.link(self.real)
        before = self.read("實際/board.json")
        with mock.patch("os.geteuid", return_value=os.geteuid() + 1):
            self.refused("別人擁有")
        self.assertEqual(self.read("實際/board.json"), before)

    def test_waits_for_the_lock_of_the_real_file(self):
        self.link(self.real)
        untouched = lambda: self.assertEqual(json.loads(self.read("實際/board.json")), board(1))
        self.assertEqual(self.while_waiting(self.real + ".lock", self.add, untouched), "寫了")
        self.assertEqual(len(json.loads(self.read("實際/board.json"))["items"]), 1)

    def test_target_swapped_while_waiting_for_the_lock(self):
        """等鎖的時候，指到的檔被刪掉、捷徑被改指、或變成別人的：報錯，什麼都不寫"""
        other, uid, real_uid = json.dumps(board(3)), os.geteuid(), os.geteuid
        def someone_else():
            os.geteuid = lambda: uid + 1
        self.addCleanup(setattr, os, "geteuid", real_uid)
        for how, change, why in (("刪掉", lambda: os.unlink(self.real), "打不開"),
                                 ("改指", lambda: self.link(self.path("實際/other.json")), "再試一次"),
                                 ("別人的", someone_else, "別人擁有")):
            with self.subTest(how):
                self.write("實際/board.json", board(1))
                self.write("實際/other.json", other)
                self.link(self.real)
                self.assertIn(why, self.while_waiting(self.real + ".lock", self.add, change))
                os.geteuid = real_uid
                self.assertEqual(os.path.exists(self.real), how != "刪掉", "不能在那裡建出空看板")
                self.assertEqual(self.read("實際/other.json"), other)
                if how != "刪掉":
                    self.assertEqual(json.loads(self.read("實際/board.json")), board(1))

    def test_planted_links_are_never_followed(self):
        """實際檔的資料夾裡被放了同名的鎖或暫存檔捷徑：不能跟著寫出去"""
        self.link(self.real)
        self.write("別的.json", "別動我")
        os.symlink(self.path("別的.json"), self.path("實際/.collab.%d.tmp" % os.getpid()))
        self.add()
        self.assertEqual(self.read("別的.json"), "別動我")
        os.unlink(self.real + ".lock")
        os.symlink(self.path("不存在的鎖"), self.real + ".lock")
        with self.assertRaises(self.todo.CollabFileError):
            self.add()
        self.assertFalse(os.path.exists(self.path("不存在的鎖")))
        self.assertEqual(len(json.loads(self.read("實際/board.json"))["items"]), 1)

    def test_lock_that_is_not_a_file_is_refused(self):
        self.link(self.real)
        os.mkfifo(self.real + ".lock")
        with self.assertRaises(self.todo.CollabFileError) as e:
            self.add()
        self.assertIn("不是一般檔案", str(e.exception))
        self.assertEqual(json.loads(self.read("實際/board.json")), board(1))

    def test_failed_write_leaves_nothing_behind(self):
        self.link(self.real)
        before = self.read("實際/board.json")
        with mock.patch("os.fsync", side_effect=OSError(28, "磁碟滿了")):
            with self.assertRaises(self.todo.CollabFileError):
                self.add()
        self.assertEqual(self.read("實際/board.json"), before)
        self.assertEqual([n for n in os.listdir(self.path("實際")) if n.endswith(".tmp")], [])


class AskBackup(Base):
    def ask(self):
        return self.todo._append_unattended_ask_goal(self.path("collab.json"), "要不要發布", None, None)

    def test_shrunk_board_keeps_larger_backup(self):
        self.write("collab.json", board(1))
        self.write("collab.json.bak", board(20))
        self.ask()
        self.assertEqual(len(json.loads(self.read("collab.json.bak"))["goals"]), 20)
        self.assertEqual(len(json.loads(self.read("collab.json"))["goals"]), 2)

    def test_normal_board_still_rotates_backup(self):
        self.write("collab.json", board(5))
        self.write("collab.json.bak", board(3))
        self.ask()
        self.assertEqual(len(json.loads(self.read("collab.json.bak"))["goals"]), 5)

    def test_unreadable_backup_is_left_alone(self):
        self.write("collab.json", board(2))
        self.write("collab.json.bak", board(20))
        os.chmod(self.path("collab.json.bak"), 0)
        self.ask()
        os.chmod(self.path("collab.json.bak"), 0o600)
        self.assertEqual(len(json.loads(self.read("collab.json.bak"))["goals"]), 20)
        self.assertEqual(len(json.loads(self.read("collab.json"))["goals"]), 3)

    def test_broken_board_never_replaces_good_backup(self):
        rotate = self.todo._collab_backup_should_rotate
        self.write("collab.json.bak", board(20))
        for bad in (b"{", b"\xff\xfe", b"[]", b"null", b"3"):
            self.assertFalse(rotate(self.path("collab.json"), bad), bad)
        good = json.dumps(board(1)).encode()
        for bad in ("{", "[]", "null", "3"):
            self.write("collab.json.bak", bad)
            self.assertTrue(rotate(self.path("collab.json"), good), bad)

    def test_broken_board_stops_before_touching_anything(self):
        for bad in ("{", "[]"):
            self.write("collab.json", bad)
            self.write("collab.json.bak", board(20))
            with self.assertRaises(SystemExit):
                self.ask()
            self.assertEqual(self.read("collab.json"), bad)
            self.assertEqual(len(json.loads(self.read("collab.json.bak"))["goals"]), 20)

    def test_symlinked_backup_still_stops_the_write(self):
        self.write("collab.json", board(2))
        self.write("elsewhere.json", board(20))
        os.symlink(self.path("elsewhere.json"), self.path("collab.json.bak"))
        with self.assertRaises(SystemExit):
            self.ask()
        self.assertEqual(len(json.loads(self.read("collab.json"))["goals"]), 2)

    def test_missing_or_broken_backup_is_replaced(self):
        for broken in (None, "{壞掉"):
            self.write("collab.json", board(2))
            if broken is not None:
                self.write("collab.json.bak", broken)
            self.ask()
            self.assertEqual(len(json.loads(self.read("collab.json.bak"))["goals"]), 2)


class BrokenElements(Base):
    """主檔有壞掉的元素（空值、缺必要欄位）時，不能只看陣列長度就蓋掉好備份；三條寫入路都一樣"""
    GOOD = {"items": [], "goals": [{"id": "g", "title": "目標", "status": "active", "steps": [{"id": "s", "text": "步驟", "state": "todo"}]}]}

    def writers(self):
        yield "ask", lambda: self.todo._append_unattended_ask_goal(self.path("collab.json"), "要不要發布", None, None)
        yield "edit", lambda: self.todo.edit(lambda d: d["items"].append({"id": "n", "col": "locked", "text": "新的"}), whole=True)
        yield "bug-report", lambda: self.todo._append_collab_item_lossless(self.path("collab.json"), {"id": "n", "col": "verify", "text": "回報"})

    def events(self):
        folder = self.path("events")
        return "".join(self.read(os.path.join("events", n)) for n in sorted(os.listdir(folder))) if os.path.isdir(folder) else ""

    def test_broken_elements_never_replace_good_backup(self):
        step = {"id": "s", "text": "步驟"}
        for broken in ([None, None, None], [{"id": "g", "status": "active", "steps": [step, step, step]}],
                       [{"id": "g", "title": "目標", "status": "active", "steps": [step, step, step]}], ["字串", 3, 4]):
            for name, write in self.writers():
                self.write("collab.json", {"items": [], "goals": broken})
                self.write("collab.json.bak", self.GOOD)
                before = self.events().count("保留原本的備份")
                write()
                self.assertEqual(json.loads(self.read("collab.json.bak")), self.GOOD, (name, broken))
                self.assertEqual(self.events().count("保留原本的備份"), before + 1, "保住備份要留一筆紀錄：%s" % name)

    def kept(self):
        return [self.read(n) for n in sorted(os.listdir(self.dir)) if n.startswith("collab.json.bak-complete-")]

    def clear_kept(self):
        for n in os.listdir(self.dir):
            if n.startswith("collab.json.bak-complete-"):
                os.unlink(self.path(n))

    def test_complete_backup_survives_when_broken_board_has_more(self):
        goal = lambda i: {"id": "g%d" % i, "title": "目標", "status": "active", "steps": []}
        broken = {"items": [], "goals": [{"id": "g", "status": "active", "steps": []}, goal(2), goal(3), goal(4)]}
        for name, write in self.writers():
            self.clear_kept()
            self.write("collab.json", broken)
            self.write("collab.json.bak", self.GOOD)
            write()
            self.assertEqual([json.loads(k) for k in self.kept()], [self.GOOD], "%s：完整的那份不能消失" % name)
            self.assertEqual(json.loads(self.read("collab.json.bak")), broken, "%s：備份照常往前" % name)
            write()
            self.assertEqual(len(self.kept()), 1, "%s：同一筆壞的不重複留" % name)
            # 換另一個壞掉、數量一樣：那時的備份也要留
            second = json.loads(self.read("collab.json"))
            self.write("collab.json.bak", second)
            second["goals"][0], second["goals"][1] = goal(1), {"id": "g2", "steps": []}
            second["goals"] += [goal(8), goal(9)]
            self.write("collab.json", second)
            write()
            self.assertEqual(len(self.kept()), 2, name)

    def broken_first(self, note):
        goal = lambda i: {"id": "g%d" % i, "title": "目標", "status": "active", "steps": []}
        return {"items": [], "goals": [{"id": "g", "status": "active", "steps": [{"id": "s", "text": note, "state": "todo"}]}, goal(2), goal(3), goal(4)]}

    def test_link_to_backup_is_not_a_kept_copy(self):
        for name, write in self.writers():
            self.clear_kept()
            self.write("collab.json", self.broken_first("一"))
            self.write("collab.json.bak", self.GOOD)
            os.symlink(self.path("collab.json.bak"), self.path("collab.json.bak-complete-link"))
            write()
            os.unlink(self.path("collab.json.bak-complete-link"))
            self.assertEqual([json.loads(k) for k in self.kept()], [self.GOOD], name)

    def test_backup_linked_outside_is_never_copied(self):
        with tempfile.TemporaryDirectory() as outside:
            target = os.path.join(outside, "other.json")
            with open(target, "w", encoding="utf-8") as f:
                json.dump({"items": [], "goals": [dict(self.GOOD["goals"][0], title="外部內容不可外流")]}, f, ensure_ascii=False)
            for name, write in self.writers():
                self.write("collab.json", self.broken_first("一"))
                os.symlink(target, self.path("collab.json.bak"))
                if name == "ask":
                    with self.assertRaises(SystemExit):
                        write()
                else:
                    write()
                self.assertEqual(os.readlink(self.path("collab.json.bak")), target, name)
                os.unlink(self.path("collab.json.bak"))
                for n in os.listdir(self.dir):
                    if os.path.isfile(self.path(n)):
                        self.assertNotIn("外部內容不可外流", self.read(n), (name, n))

    def test_linked_board_is_not_copied_into_backup(self):
        """看板本身是連結時，不把外面的內容複製進看板資料夾；備份放在實際檔旁邊"""
        with tempfile.TemporaryDirectory() as outside:
            target = os.path.join(outside, "other.json")
            with open(target, "w", encoding="utf-8") as f:
                json.dump(self.GOOD, f)
            os.symlink(target, self.path("collab.json"))
            dict(self.writers())["edit"]()
            self.assertFalse(os.path.exists(self.path("collab.json.bak")))
            with open(target + ".bak", encoding="utf-8") as f:
                self.assertEqual(json.load(f), self.GOOD)

    def test_changing_broken_element_keeps_one_copy(self):
        for name, write in self.writers():
            self.clear_kept()
            self.write("collab.json", self.broken_first("一"))
            self.write("collab.json.bak", self.GOOD)
            write()
            for note in ("二", "三", "四"):
                board = json.loads(self.read("collab.json"))
                board["goals"][0] = self.broken_first(note)["goals"][0]
                self.write("collab.json", board)
                write()
                self.assertEqual(json.loads(self.read("collab.json.bak")), board, name)
            self.assertEqual([json.loads(k) for k in self.kept()], [self.GOOD], name)

    def test_backup_not_replaced_when_complete_copy_cannot_be_kept(self):
        broken = json.dumps({"goals": [None] + [{"id": "g%d" % i, "title": "目標", "status": "active", "steps": []} for i in range(5)]}).encode()
        self.write("collab.json.bak", self.GOOD)
        os.chmod(self.dir, 0o555)
        try:
            self.assertFalse(self.todo._collab_backup_should_rotate(self.path("collab.json"), broken))
        finally:
            os.chmod(self.dir, 0o755)

    def test_same_standard_as_app(self):
        """App 的 boardHealth 用同一份案例測（DataSafetyRound3Tests），兩邊要一致"""
        with open(os.path.join(HERE, "board-health-cases.json"), encoding="utf-8") as f:
            for case in json.load(f):
                valid, bad = self.todo._board_health(case["board"])
                self.assertEqual((valid, len(bad)), (case["valid"], case["bad"]), case["name"])

    def test_symlinked_backup_is_left_alone(self):
        """跟 App 一樣：.bak 是符號連結就不動它（ask 會整次拒絕，見 AskBackup）"""
        for name, write in list(self.writers())[1:]:
            self.write("collab.json", self.GOOD)
            self.write("elsewhere.json", {"items": []})
            os.symlink(self.path("elsewhere.json"), self.path("collab.json.bak"))
            write()
            self.assertTrue(os.path.islink(self.path("collab.json.bak")), name)
            os.unlink(self.path("collab.json.bak"))

    def test_good_board_replaces_broken_backup(self):
        for name, write in self.writers():
            self.write("collab.json", self.GOOD)
            self.write("collab.json.bak", {"items": [], "goals": [None] * 9})
            write()
            self.assertEqual(json.loads(self.read("collab.json.bak")), self.GOOD, name)

    def test_healthy_rotation_unchanged(self):
        for name, write in self.writers():
            self.write("collab.json", dict(self.GOOD, findings=[{"id": "f", "text": "發現"}]))
            self.write("collab.json.bak", self.GOOD)
            write()
            self.assertIn("findings", json.loads(self.read("collab.json.bak")), name)
        self.assertEqual(self.events(), "")

    def test_unreadable_backup_is_left_alone(self):
        for name, write in self.writers():
            self.write("collab.json", self.GOOD)
            self.write("collab.json.bak", dict(self.GOOD, findings=[{"id": "f", "text": "發現"}]))
            os.chmod(self.path("collab.json.bak"), 0)
            write()
            os.chmod(self.path("collab.json.bak"), 0o600)
            self.assertIn("findings", json.loads(self.read("collab.json.bak")), name)


class PlantedLinks(Base):
    """同名的鎖、暫存檔、或檔案本身被換成捷徑：handoff 的待完成清單與 bug-report 都不能跟著寫出去"""
    FIXED = "ab12cd"

    def setUp(self):
        super().setUp()
        self.write("別的.json", "別動我")

    def cases(self):
        yield "handoff", "handoff-pending.json", {"old": {"newID": "old"}}, lambda: self.todo.handoff_pending_update(lambda p: p.__setitem__("new", {"newID": "new"}))
        yield "bug-report", "collab.json", board(1), lambda: self.todo._append_collab_item_lossless(self.path("collab.json"), {"id": self.FIXED, "col": "verify", "text": "回報"})

    def quiet(self, write):
        """要用看得懂的方式停下來，不是丟出 OSError"""
        with self.assertRaises((SystemExit, self.todo.CollabFileError)):
            write()

    def test_old_predictable_temp_names_are_not_followed(self):
        pid = os.getpid()
        for name, file, before, write in self.cases():
            self.write(file, before)
            for tmp in ("%s.tmp.%d" % (file, pid), ".collab.%d.%s.tmp" % (pid, self.FIXED), "%s.bak.%d.tmp" % (file, pid)):
                if not os.path.lexists(self.path(tmp)):
                    os.symlink(self.path("別的.json"), self.path(tmp))
            write()
            self.assertEqual(self.read("別的.json"), "別動我", name)
            self.assertFalse(os.path.islink(self.path(file)), name)
            self.assertIn("new" if name == "handoff" else "回報", self.read(file))

    def test_linked_or_odd_lock_is_refused(self):
        for name, file, before, write in self.cases():
            for how in ("捷徑", "管道"):
                self.write(file, before)
                lock = self.path(file + ".lock")
                if os.path.lexists(lock):
                    os.unlink(lock)
                os.symlink(self.path("不存在的鎖"), lock) if how == "捷徑" else os.mkfifo(lock)
                self.quiet(write)
                self.assertFalse(os.path.exists(self.path("不存在的鎖")), name)
                self.assertEqual(json.loads(self.read(file)), before, (name, how))

    def fds(self):
        return len(os.listdir("/dev/fd"))

    def test_failed_write_leaves_original_and_no_temp(self):
        """磁碟滿、關檔才報錯、換檔失敗、按了 Ctrl-C：原檔不動、不留暫存檔、不漏關"""
        real_close, full = os.close, OSError(28, "磁碟滿了")
        def bad_close(fd):
            # 只讓寫暫存檔的那次關檔報錯（真的有關）
            writing = fcntl.fcntl(fd, fcntl.F_GETFL) & os.O_ACCMODE == os.O_WRONLY
            real_close(fd)
            if writing:
                raise full
        for name, file, before, write in self.cases():
            for how, patch in (("寫入", mock.patch("os.fsync", side_effect=full)), ("關檔", mock.patch("os.close", bad_close)),
                               ("換檔", mock.patch("os.replace", side_effect=full)), ("Ctrl-C", mock.patch("os.fsync", side_effect=KeyboardInterrupt))):
                with self.subTest((name, how)):
                    self.write(file, before)
                    fds = self.fds()
                    with patch:
                        if how == "Ctrl-C":
                            with self.assertRaises(KeyboardInterrupt):
                                write()
                        else:
                            self.quiet(write)
                    self.assertEqual(json.loads(self.read(file)), before)
                    self.assertEqual([n for n in os.listdir(self.dir) if ".tmp" in n], [])
                    self.assertEqual(self.fds(), fds, "檔案沒關")

    def test_target_that_is_not_a_file_is_refused(self):
        """檔案是管道或資料夾：馬上報錯，開過的檔要關掉"""
        for name, file, _, write in self.cases():
            for make in (os.mkfifo, os.mkdir):
                with self.subTest((name, make.__name__)):
                    make(self.path(file))
                    fds = self.fds()
                    self.quiet(write)
                    self.assertEqual(self.fds(), fds, "檔案沒關")
                    (os.unlink if make is os.mkfifo else os.rmdir)(self.path(file))

    def test_bug_report_refuses_someone_elses_board(self):
        """看板是別人擁有的一般檔：不寫回報、不留備份，不能把它換成自己的"""
        self.write("collab.json", board(1))
        with open(self.path("collab.json"), "rb") as f:
            before, inode, fds = f.read(), os.fstat(f.fileno()).st_ino, self.fds()
        uid, write = os.geteuid(), [c[3] for c in self.cases() if c[0] == "bug-report"][0]
        with mock.patch("os.geteuid", return_value=uid + 1):
            with self.assertRaises(self.todo.CollabFileError) as e:
                write()
        self.assertIn("別人擁有", str(e.exception))
        with open(self.path("collab.json"), "rb") as f:
            self.assertEqual((f.read(), os.fstat(f.fileno()).st_ino), (before, inode))
        self.assertEqual([n for n in os.listdir(self.dir) if ".bak" in n or ".tmp" in n], [])
        self.assertEqual(self.fds(), fds - 1, "檔案沒關")
        write()
        self.assertEqual(len(json.loads(self.read("collab.json"))["items"]), 1, "自己的檔照樣寫得進去")

    def test_lock_is_closed_when_it_cannot_be_checked(self):
        fds = self.fds()
        with mock.patch("os.fstat", side_effect=OSError(5, "讀不到")):
            with self.assertRaises(self.todo.CollabFileError):
                self.todo.open_lock(self.path("x"))
        self.assertEqual(self.fds(), fds)

    def test_file_swapped_for_a_link_while_waiting(self):
        """等鎖的時候檔案被換成捷徑：拿到鎖後要看得出來，外面那份不讀也不動"""
        for name, file, before, write in self.cases():
            self.write(file, before)
            self.write("外面.json", before)
            def swap():
                os.unlink(self.path(file))
                os.symlink(self.path("外面.json"), self.path(file))
            self.assertIn("符號連結", self.while_waiting(self.path(file + ".lock"), write, swap), name)
            self.assertTrue(os.path.islink(self.path(file)), name)
            self.assertEqual(json.loads(self.read("外面.json")), before, name)
            os.unlink(self.path(file))


class HandoffPending(Base):
    def test_failed_finish_keeps_record_and_can_be_retried(self):
        """App 說沒存好：待完成紀錄要留著，重跑同一個指令接著完成後才拿掉"""
        self.write("handoff-pending.json", {"new": {"oldID": "old", "oldName": "區長", "newID": "new", "newName": "交接中"}})
        self.todo.app_call = lambda *a, **k: {"ok": False, "error": "存不進去"}
        with self.assertRaises(SystemExit) as caught:
            self.todo.cmd_handoff_finish(["交接中"])
        self.assertNotEqual(caught.exception.code, 0)
        self.assertIn("new", json.loads(self.read("handoff-pending.json")))
        self.todo.app_call = lambda *a, **k: {"ok": True, "new": "區長", "newId": "new"}
        self.todo.cmd_handoff_finish(["交接中"])
        self.assertEqual(json.loads(self.read("handoff-pending.json")), {})

    def add(self):
        self.todo.handoff_pending_update(lambda p: p.__setitem__("new", {"newID": "new"}))

    def test_missing_file_starts_empty(self):
        self.add()
        self.assertEqual(json.loads(self.read("handoff-pending.json")), {"new": {"newID": "new"}})

    def test_broken_file_is_left_alone(self):
        for broken in ('{"old": {"newID": "old"}', "[]", ""):
            self.write("handoff-pending.json", broken)
            with self.assertRaises(self.todo.CollabFileError):
                self.add()
            self.assertEqual(self.read("handoff-pending.json"), broken)

    def test_unreadable_file_is_left_alone(self):
        self.write("handoff-pending.json", {"old": {"newID": "old"}})
        os.chmod(self.path("handoff-pending.json"), 0)
        try:
            with self.assertRaises(self.todo.CollabFileError):
                self.add()
        finally:
            os.chmod(self.path("handoff-pending.json"), 0o600)
        self.assertEqual(json.loads(self.read("handoff-pending.json")), {"old": {"newID": "old"}})

    def test_handoff_stops_before_creating_chat(self):
        self.write("handoff-pending.json", "{壞掉")
        calls = []
        def app_call(req, *a, **k):
            calls.append(req["cmd"])
            return {"ok": False, "error": "測試不該走到這裡"}
        self.todo.app_call = app_call
        with self.assertRaises(SystemExit):
            self.todo.cmd_handoff(["某聊天室"])
        self.assertEqual(calls, [])

    def test_refused_target_never_starts_summary(self):
        """沙盒聊天室由 App 拒絕：讀整段對話的 handoff-prep 不可以被執行"""
        self.todo.app_call = lambda *a, **k: {"ok": False, "error": "沙盒聊天室請在 App 裡按右鍵交接"}
        self.todo.subprocess = type("NoRun", (), {"run": staticmethod(lambda *a, **k: self.fail("不該執行摘要"))})
        with self.assertRaises(SystemExit) as caught:
            self.todo.cmd_handoff(["某聊天室"])
        self.assertNotEqual(caught.exception.code, 0)

    def test_finish_does_not_call_app_when_list_is_broken(self):
        self.write("handoff-pending.json", "{壞掉")
        self.todo.app_call = lambda *a, **k: self.fail("不該呼叫 App")
        with self.assertRaises(SystemExit) as caught:
            self.todo.cmd_handoff_finish(["某聊天室"])
        self.assertNotEqual(caught.exception.code, 0)


class HandoffFlow(Base):
    """交接整個流程：記不下來的話，要在動手之前就停；已經動手了，就講清楚做到哪、怎麼接"""
    PENDING = {"new-1": {"oldID": "old-1", "oldName": "區長", "newID": "new-1", "newName": "區長（交接中-1）"}}

    def setUp(self):
        super().setUp()
        self.calls, self.after, self.finished = [], {}, []
        self.write("交接檔.md", "# 交接")
        self.todo.LOCK_WAIT = 0.2
        self.todo.app_call = self.app_call
        self.todo.subprocess = type("FakePrep", (), {"run": self.prep, "TimeoutExpired": subprocess.TimeoutExpired})
        self.write("handoff-pending.json", self.PENDING)

    def tearDown(self):
        os.chmod(self.dir, 0o755)
        super().tearDown()

    def step(self, name):
        self.calls.append(name)
        self.after.get(name, lambda: None)()

    def prep(self, *a, **k):
        self.step("prep")
        return subprocess.CompletedProcess(a, 0, self.path("交接檔.md") + "\n", "")

    def app_call(self, req, *a, **k):
        self.step(req["cmd"])
        if req["cmd"] == "handoff_finish":
            self.finished.append((req["oldID"], req["newID"]))
        return {"handoff_info": {"ok": True, "id": "old-2", "name": "施工", "commander": "總指揮"},
                "handoff_create": {"ok": True, "id": "new-2", "name": req.get("name")},
                "handoff_send": {"ok": True}, "handoff_finish": {"ok": True, "new": "區長", "newId": "new-1"}}[req["cmd"]]

    def run_it(self, finish=False):
        """回傳 (結束碼, 印出來的)"""
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            try:
                self.todo.cmd_handoff_finish(["區長（交接中-1）"]) if finish else self.todo.cmd_handoff(["施工"])
                code = 0
            except SystemExit as e:
                code = e.code
        return code, out.getvalue()

    def test_model_choice_is_not_replaced_by_the_old_chats_model(self):
        """內附的 handoff-prep 要知道舊聊天室是哪一家，但新聊天室用使用者指定的模型；沒指定是 sonnet"""
        prep_args, created = [], []
        real_call, real_prep = self.app_call, self.prep

        def app_call(req, *a, **k):
            if req["cmd"] == "handoff_create":
                created.append(req["model"])
            reply = real_call(req, *a, **k)
            return dict(reply, model=self.old_model) if req["cmd"] == "handoff_info" else reply

        def prep(args, **k):
            prep_args.append(args)
            return real_prep(args, **k)

        self.todo.app_call = app_call
        self.todo.subprocess.run = staticmethod(prep)
        with mock.patch.dict(os.environ):
            os.environ.pop("CODENV_HANDOFF_PREP", None)
            for self.old_model, chosen, expected, engine in [
                    ("opus", ["--model", "haiku"], "haiku", "claude"), ("", ["--model", "claude-opus-5-6"], "claude-opus-5-6", "claude"),
                    ("opus", [], "sonnet", "claude"), ("", [], "sonnet", "claude"),
                    ("codex:gpt-6.3-astra", ["--model", "opus"], "opus", "codex"), ("agy:gemini-4-neon-high", [], "sonnet", "agy")]:
                with self.subTest(old=self.old_model, chosen=chosen):
                    self.write("handoff-pending.json", self.PENDING)
                    with contextlib.redirect_stdout(io.StringIO()):
                        self.todo.cmd_handoff(["施工"] + chosen)
                    self.assertEqual(created.pop(), expected)
                    self.assertEqual(json.loads(self.read("handoff-pending.json"))["new-2"]["model"], expected)
                    self.assertEqual(os.path.basename(prep_args[-1][0]), "handoff-prep")
                    self.assertEqual(prep_args[-1][prep_args[-1].index("--engine") + 1], engine, "交接摘要要照舊聊天室那一家讀")

    # 會讓清單記不下來的幾種狀況
    def lock_held(self):
        fd = os.open(self.path("handoff-pending.json.lock"), os.O_CREAT | os.O_RDWR, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX)
        self.addCleanup(os.close, fd)

    def read_only_folder(self):
        with open(self.path("handoff-pending.json.lock"), "a"):
            pass
        os.chmod(self.dir, 0o555)

    def lock_without_permission(self):
        with open(self.path("handoff-pending.json.lock"), "a"):
            pass
        os.chmod(self.path("handoff-pending.json.lock"), 0)

    def linked_list(self):
        os.rename(self.path("handoff-pending.json"), self.path("真的清單.json"))
        os.symlink(self.path("真的清單.json"), self.path("handoff-pending.json"))

    def linked_lock(self):
        with contextlib.suppress(FileNotFoundError):
            os.unlink(self.path("handoff-pending.json.lock"))
        os.symlink(self.path("不存在的鎖"), self.path("handoff-pending.json.lock"))

    def pipe_list(self):
        os.unlink(self.path("handoff-pending.json"))
        os.mkfifo(self.path("handoff-pending.json"))

    TROUBLES = ("lock_held", "read_only_folder", "lock_without_permission", "linked_list", "linked_lock", "pipe_list")

    def for_each_trouble(self, check):
        """每種狀況都從全新的暫存資料夾開始"""
        for trouble in self.TROUBLES:
            with self.subTest(trouble):
                self.tearDown()
                self.setUp()
                try:
                    check(getattr(self, trouble))
                finally:
                    self.doCleanups()

    def test_normal_flow(self):
        code, out = self.run_it()
        self.assertEqual((code, self.calls), (0, ["handoff_info", "prep", "handoff_create", "handoff_send"]), out)
        self.assertEqual(sorted(json.loads(self.read("handoff-pending.json"))), ["new-1", "new-2"])
        self.assertEqual(self.run_it(finish=True)[0], 0)
        self.assertEqual(sorted(json.loads(self.read("handoff-pending.json"))), ["new-2"])
        self.assertEqual([n for n in os.listdir(self.dir) if ".tmp" in n], [])

    def check_after_the_fact(self, code, out, calls, parts):
        self.assertEqual((code, self.calls), (1, calls), out)
        for part in parts:
            self.assertIn(part, out)
        for wrong in ("原檔沒動", "沒有改任何東西", "沒有動到"):
            self.assertNotIn(wrong, out)

    def test_trouble_before_starting_stops_everything(self):
        for finish in (False, True):
            def check(trouble):
                trouble()
                code, out = self.run_it(finish)
                self.assertEqual((code, self.calls), (1, []), out)
                self.assertIn("沒有動到任何聊天室", out)
            self.for_each_trouble(check)

    def test_trouble_while_writing_the_summary_stops_before_creating(self):
        def check(trouble):
            self.after["prep"] = trouble
            code, out = self.run_it()
            self.assertEqual((code, self.calls), (1, ["handoff_info", "prep"]), out)
            self.assertIn("沒有動到任何聊天室", out)
        self.for_each_trouble(check)

    def test_trouble_after_creating_says_what_happened(self):
        def check(trouble):
            self.after["handoff_create"] = trouble
            self.check_after_the_fact(*self.run_it(), ["handoff_info", "prep", "handoff_create"],
                                      ("新聊天室已經建好", "施工（交接中-", "id new-2", self.path("交接檔.md"),
                                       'codenv-todo archive "new-2"', "再重跑一次 handoff"))
        self.for_each_trouble(check)

    def test_trouble_after_finishing_says_it_is_done(self):
        def check(trouble):
            self.after["handoff_finish"] = trouble
            self.check_after_the_fact(*self.run_it(finish=True), ["handoff_finish"],
                                      ("交接已經完成", "「區長」已封存", "id new-1", "重跑同一個 handoff-finish", "取消封存"))
        self.for_each_trouble(check)

    def fix_trouble(self):
        """照訊息說的「排除原因」：放開鎖、權限改回來、捷徑與管道換回原本的檔"""
        self.after.clear()
        self.doCleanups()
        os.chmod(self.dir, 0o755)
        lock, file = self.path("handoff-pending.json.lock"), self.path("handoff-pending.json")
        if os.path.lexists(lock):
            os.unlink(lock)
        if os.path.islink(file) or not os.path.isfile(file):
            os.unlink(file)
            self.write("handoff-pending.json", self.pending)

    def test_running_finish_again_clears_only_that_record(self):
        """清單沒清掉，排除原因後重跑同一個指令：對 App 說的是同一筆（它會認得已完成，見 HandoffFieldsTests 的重跑測試），只清那一筆"""
        def check(trouble):
            other = {"oldID": "old-9", "oldName": "別人", "newID": "new-9", "newName": "別人（交接中-9）"}
            self.pending = dict(self.PENDING, **{"new-9": other})
            self.write("handoff-pending.json", self.pending)
            self.after["handoff_finish"] = trouble
            self.assertEqual(self.run_it(finish=True)[0], 1)
            self.fix_trouble()
            self.assertEqual(json.loads(self.read("handoff-pending.json")), self.pending, "測試前提：這筆還在")
            code, out = self.run_it(finish=True)
            self.assertEqual((code, self.finished), (0, [("old-1", "new-1")] * 2), out)
            self.assertEqual(json.loads(self.read("handoff-pending.json")), {"new-9": other})
        self.for_each_trouble(check)


if __name__ == "__main__":
    unittest.main(verbosity=1)
