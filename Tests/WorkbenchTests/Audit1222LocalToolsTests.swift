import AppKit
import Darwin
import JavaScriptCore
import WebKit
import XCTest
@testable import Workbench

/// 12/22 第二輪審查第 7 份（本機工具與前端）的重現。全部用暫存資料夾、假的鑰匙圈讀取、自己開的子程序；不連網、不開模型。
final class Audit1222LocalToolsTests: XCTestCase {
    private static let model = "ext:qwen4-35b-a3b-custom-qwen4-zhtw"
    private var dirs: [URL] = []
    private let owned = OwnedProcesses()
    private let savedReader = KeyVault.reader
    private let savedTimeout = LocalBridge.bashTimeout

    override func tearDown() {
        owned.killAll()
        KeyVault.testStore = nil
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs.removeAll()
        KeyVault.reader = savedReader
        LocalBridge.bashTimeout = savedTimeout
        ReorderDrop.dragging = nil
        super.tearDown()
    }

    private func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("audit1222-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        dirs.append(d)
        return d
    }

    /// 轉著主執行緒等條件成立
    @discardableResult
    private func spin(_ timeout: TimeInterval = 8, until cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return cond()
    }

    private func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    /// group：父程序可能已經結束時，給指令自己的程序群組來認
    private func readPID(_ url: URL, timeout: TimeInterval = 8, group: pid_t? = nil) -> pid_t? {
        var pid: pid_t?
        spin(timeout) {
            pid = (try? String(contentsOf: url, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return pid != nil
        }
        if let pid { owned.track(pid, group: group) }
        return pid
    }

    private func makeTestTheme() -> Theme {
        Theme(
            font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
            boldFont: NSFont.monospacedSystemFont(ofSize: 14, weight: .bold),
            lineSpacing: 1,
            light: Theme.defaultLight,
            dark: Theme.defaultDark
        )
    }

    // MARK: 1. Read 遇到 CRLF

    func testReadShowsEveryLineOfCRLFFile() throws {
        let dir = try tempDir()
        let body = (1...300).map { "line \($0) content" }.joined(separator: "\r\n")
        try Data(body.utf8).write(to: dir.appendingPathComponent("a.cpp"))
        for external in [false, true] {
            let (out, ok) = LocalBridge.file("Read", ["file_path": "a.cpp"], dir: dir.path, external: external)
            XCTAssertTrue(ok)
            XCTAssertTrue(out.contains("   300\tline 300 content\n"), "最後一行要讀得到（external=\(external)），實際結尾：\(out.suffix(60))")
            XCTAssertFalse(out.contains("\r"), "給模型看的內容不要夾 \\r")
        }
        let (part, _) = LocalBridge.file("Read", ["file_path": "a.cpp", "offset": 200, "limit": 2], dir: dir.path)
        XCTAssertEqual(part, "   200\tline 200 content\n   201\tline 201 content\n")
    }

    func testEditExplainsCRLFAndKeepsLineEndings() throws {
        let dir = try tempDir()
        let f = dir.appendingPathComponent("a.cpp")
        try Data("int a;\r\nint b;\r\nint c;\r\n".utf8).write(to: f)
        let (msg, ok) = LocalBridge.file("Edit", ["file_path": "a.cpp", "old_string": "int a;\nint b;", "new_string": "int x;"], dir: dir.path)
        XCTAssertFalse(ok)
        XCTAssertTrue(msg.contains("CRLF"), "要說明是換行不同，實際：\(msg)")
        XCTAssertEqual(try Data(contentsOf: f), Data("int a;\r\nint b;\r\nint c;\r\n".utf8), "找不到時不得動檔案")
        let (_, ok2) = LocalBridge.file("Edit", ["file_path": "a.cpp", "old_string": "int a;\r\nint b;", "new_string": "int x;\r\nint b;"], dir: dir.path)
        XCTAssertTrue(ok2)
        XCTAssertEqual(try Data(contentsOf: f), Data("int x;\r\nint b;\r\nint c;\r\n".utf8))
        let (msg3, _) = LocalBridge.file("Edit", ["file_path": "a.cpp", "old_string": "沒有這段\n第二行", "new_string": ""], dir: dir.path)
        XCTAssertFalse(msg3.contains("CRLF"), "真的沒有這段就不要怪換行：\(msg3)")
    }

    // MARK: 2. CRLF 的其他切行處

    func testCodexSidesSeparatesOldAndNewForCRLFDiff() {
        let diff = "--- a/x.cpp\n+++ b/x.cpp\n@@ -1,3 +1,3 @@\n int a;\r\n-int b = 1;\r\n+int b = 2;\r\n int c;\r\n"
        let (old, new) = CodexBridge.sides(diff)
        XCTAssertNotEqual(old, new)
        XCTAssertTrue(old.contains("int b = 1;") && !old.contains("int b = 2;"), old)
        XCTAssertTrue(new.contains("int b = 2;") && !new.contains("int b = 1;"), new)
    }

    func testCodexSidesStillShowsLineEndingOnlyChange() {
        let (old, new) = CodexBridge.sides("@@ -1 +1 @@\n-int a;\n+int a;\r\n")
        XCTAssertNotEqual(old, new, "只改換行的改動不能變成「沒有任何變更」")
    }

    func testGitDiffLinesSplitCRLF() {
        let lines = GitPanelModel.diffLines("@@ -1,3 +1,3 @@\n line1\r\n-old\r\n+new\r\n line3\r\n").map(String.init)
        XCTAssertEqual(lines, ["@@ -1,3 +1,3 @@", " line1", "-old", "+new", " line3", ""])
    }

    func testCopilotPermissionPathsSeeEveryFileInCRLFPatch() {
        let patch = "*** Begin Patch\r\n*** Add File: inside.txt\r\n+hi\r\n*** Update File: /etc/outside.txt\r\n+x\r\n*** End Patch\r\n"
        XCTAssertEqual(CopilotRequestPaths.scan(["rawInput": patch], kind: "edit", directory: "/x"), ["inside.txt", "/etc/outside.txt"],
                       "漏看任何一個檔，會把資料夾外的改動當成資料夾內")
    }

    /// true＝「接受修改」自動放行，false＝跳核准卡
    private func copilotAutoAllows(_ toolCall: [String: Any], in dir: URL) -> Bool {
        let b = CopilotBridge(session: UUID(), directory: dir.path, model: "auto", transcriptURL: dir.appendingPathComponent("c.jsonl"),
                              loadSessionID: { nil }, saveSessionID: { _ in })
        b.mode = "acceptEdits"
        var allowed = false, asked = false
        b.send = { o in
            if ((o["result"] as? [String: Any])?["outcome"] as? [String: Any])?["optionId"] as? String == "allow" { allowed = true }
        }
        b.emit = { if $0["type"] as? String == "control_request" { asked = true } }
        b.incoming(["jsonrpc": "2.0", "id": "p", "method": "session/request_permission",
                    "params": ["toolCall": toolCall, "options": [["kind": "allow_once", "optionId": "allow"], ["kind": "reject_once", "optionId": "no"]]]])
        XCTAssertNotEqual(allowed, asked, "放行和詢問要剛好一個：\(toolCall)")
        return allowed
    }

    /// Copilot CLI 1.0.129 只剩這兩個檔位；送別的（例如拿掉的 efficiency）copilot 會直接結束，聊天室開不起來
    func testCopilotOnlyUsesAutoTiersTheCLIStillHas() {
        for effort in CopilotBridge.levels.map(Optional.some) + [nil, "xhigh"] {
            let a = CopilotBridge.arguments(model: "auto", effort: effort)
            let tier = a.firstIndex(of: "--auto-tier").map { a[$0 + 1] }
            XCTAssertTrue(["balance", "intelligence"].contains(tier), "強度 \(effort ?? "沒設")：\(tier ?? "沒帶")")
        }
        XCTAssertEqual(CopilotBridge.tier("low"), "balance")
        XCTAssertEqual(CopilotBridge.tier("high"), "intelligence")
    }

    private func copilotEdit(_ raw: Any, locations: [[String: Any]]? = nil) -> [String: Any] {
        var c: [String: Any] = ["kind": "edit", "toolCallId": "call_1", "title": "Update file", "status": "pending", "rawInput": raw]
        if let locations { c["locations"] = locations }
        return c
    }

    /// Copilot CLI 1.0.129 真的送出來的核准請求（12/22 在暫存資料夾抓的，只換掉資料夾）
    private func capturedCopilotEdits(_ dir: String) -> [(name: String, call: [String: Any])] {
        func call(_ file: String, _ title: String, _ diff: String) -> [String: Any] {
            ["toolCallId": "custom_call_1", "title": title, "kind": "edit", "status": "pending",
             "rawInput": ["fileName": "\(dir)/\(file)", "diff": diff], "locations": [["path": "\(dir)/\(file)"]]]
        }
        func update(_ file: String, _ hunk: String, from: String? = nil) -> String {
            let a = "a\(dir)/\(from ?? file)", b = "b\(dir)/\(file)"
            return "\ndiff --git \(a) \(b)\nindex 0000000..0000000 100644\n--- \(a)\n+++ \(b)\n\(hunk)\n"
        }
        func create(_ file: String, _ hunk: String) -> String {
            "\ndiff --git a\(dir)/\(file) b\(dir)/\(file)\ncreate file mode 100644\nindex 0000000..0000000\n--- a/dev/null\n+++ b\(dir)/\(file)\ncopilot:whole-file-v1\n\(hunk)\n\n"
        }
        return [
            ("新增檔", call("new.txt", "Create file", create("new.txt", "@@ -1,0 +1,2 @@\n+one\n+two"))),
            ("新增檔（空格與中文檔名）", call("sub dir/中文 檔.txt", "Create file", create("sub dir/中文 檔.txt", "@@ -1,0 +1,1 @@\n+hi"))),
            ("改檔", call("old.txt", "Update file", update("old.txt", "@@ -1,4 +1,4 @@\n alpha\n-beta\n+BETA\n gamma\n "))),
            ("改檔（檔尾沒有換行）", call("noeol.txt", "Update file", update("noeol.txt", "@@ -1,1 +1,1 @@\n-noeol\n+done"))),
            ("改名又改內容", call("moved.txt", "Move and update file", update("moved.txt", "@@ -1,3 +1,3 @@\n m1\n-m2\n+M2\n ", from: "mv.txt"))),
            ("刪除檔", call("gone.txt", "Delete file",
                         "\ndiff --git a\(dir)/gone.txt b/dev/null\nindex 0000000..0000000 100644\n--- a\(dir)/gone.txt\n+++ b/dev/null\ncopilot:whole-file-v1\n@@ -1,1 +0,0 @@\n-x\n\n")),
        ]
    }

    /// 正常的請求都要照舊自動放行。1～6 是實際抓到的；其餘是 CopilotBridge.tool() 認得的寫法
    func testCopilotStillAutoAllowsNormalRequests() throws {
        let dir = try tempDir(), at = [["path": "a.txt"]]
        let bare = "@@ -1 +1 @@\n-a\n+b\n"
        let git = "diff --git a/a.txt b/a.txt\nindex 1..2 100644\n--- a/a.txt\n+++ b/a.txt\n@@ -1,2 +1,2 @@\n x\n-y\n+z\n"
        let v4a = "*** Begin Patch\n*** Update File: a.txt\n@@\n-y\n+z\n"
        let normal = capturedCopilotEdits(dir.path) + [
            ("path 加 git 差異", copilotEdit(["path": "a.txt", "diff": git])),
            ("path 加裸段落", copilotEdit(["path": "a.txt", "diff": bare])),
            ("裸段落，檔名在 locations", copilotEdit(bare, locations: at)),
            ("diff 裸段落，檔名在 locations", copilotEdit(["diff": bare], locations: at)),
            ("git 差異，檔名在 locations", copilotEdit(git, locations: at)),
            ("內容像檔頭", copilotEdit(["path": "a.sql", "diff": "--- a/a.sql\n+++ b/a.sql\n@@ -1,2 +1 @@\n--- /etc/passwd\n x\n"])),
            ("差異沒有 a/ b/", copilotEdit(["path": "a.txt", "diff": "--- a.txt\n+++ a.txt\n" + bare])),
            ("差異沒有 a/ b/，在子資料夾", copilotEdit(["path": "sub/y.txt", "diff": "--- sub/y.txt\n+++ sub/y.txt\n" + bare])),
            ("相對寫法的搬移", copilotEdit(["path": "new/a.txt", "diff": "--- a/old/a.txt\n+++ b/new/a.txt\n" + bare])),
            ("只有 git 差異", copilotEdit(git)),
            ("只有 git 差異，兩個檔", copilotEdit(git + git.replacingOccurrences(of: "a.txt", with: "b c.txt"))),
            ("diff 只有檔頭寫了檔名", copilotEdit(["diff": "--- a/a.txt\n+++ b/a.txt\n" + bare])),
            ("只有新增檔的差異", copilotEdit("--- /dev/null\n+++ b/n.txt\n@@ -0,0 +1 @@\n+hi\n")),
            ("只有刪除檔的差異", copilotEdit("--- a/a.txt\n+++ /dev/null\n@@ -1 +0,0 @@\n-hi\n")),
            ("apply_patch", copilotEdit(v4a + "*** Add File: b/c.txt\n+hi\n*** End Patch\n")),
            ("apply_patch 資料夾內改名", copilotEdit("*** Begin Patch\n*** Update File: a.txt\n*** Move to: b.txt\n@@\n-y\n+z\n*** End Patch\n")),
            ("讀檔", ["kind": "read", "title": "Viewing a.txt", "rawInput": ["path": "a.txt"], "locations": at]),
            ("讀檔一段", ["kind": "read", "rawInput": ["path": "a.txt", "view_range": [1, 20]], "locations": at]),
            ("搜尋", ["kind": "search", "rawInput": ["pattern": "x"]]),
            ("搜尋指定位置", ["kind": "search", "rawInput": ["pattern": "x", "paths": ["a.txt", "b"], "output_mode": "content", "-n": true, "head_limit": 20]]),
        ]
        let asked = normal.filter { !copilotAutoAllows($0.call, in: dir) }.map(\.name)
        print("Copilot 正常請求 \(normal.count) 種，會問的 \(asked.count) 種：\(asked)")
        XCTAssertEqual(asked, [])
    }

    /// 有一點認不得就要問
    func testCopilotAsksWheneverRequestIsNotFullyUnderstood() throws {
        let dir = try tempDir(), root = dir.path, at = [["path": "a.txt"]]
        let git = "diff --git a/a.txt b/a.txt\nindex 1..2 100644\n--- a/a.txt\n+++ b/a.txt\n@@ -1,2 +1,2 @@\n x\n-y\n+z\n"
        let v4a = "*** Begin Patch\n*** Update File: a.txt\n@@\n-y\n+z\n"
        let hunk = "@@ -1 +1 @@\n-a\n+b\n"
        let patches: [String: String] = [
            "資料夾外": "--- ../outside.txt\n+++ ../outside.txt\n" + hunk,
            "資料夾外，跟在正常的後面": git + "--- /etc/hosts\n+++ /etc/hosts\n" + hunk,
            "往上一層": "--- a/../../x\n+++ b/../../x\n" + hunk,
            "絕對路徑接在 a 後面": "--- a/etc/hosts\n+++ b/etc/hosts\n" + hunk,
            "從資料夾外搬進來": "--- a/../b.txt\n+++ b/a.txt\n" + hunk,
            "跟點名的檔不同": "--- a/other.txt\n+++ b/other.txt\n" + hunk,
            "多一個檔": git + git.replacingOccurrences(of: "a.txt", with: "b.txt"),
            "帶引號的檔頭": "--- \"a/../\\346.txt\"\n+++ \"b/../\\346.txt\"\n" + hunk,
            "rename": "diff --git a/a.txt b/b.txt\nsimilarity index 100%\nrename from a.txt\nrename to b.txt\n",
            "複製": git + "copy from a.txt\ncopy to ../b.txt\n",
            "行數大到溢位": "--- a/a.txt\n+++ b/a.txt\n@@ -1,\(Int.max) +1,\(Int.max) @@\nx\n@@ -1,\(Int.max) +1,\(Int.max) @@\nx\n",
            "二進位": git + "diff --git a/p.png b/p.png\nGIT binary patch\n",
            "建立連結": "diff --git a/a.txt b/a.txt\nnew file mode 120000\n--- /dev/null\n+++ b/a.txt\n@@ -0,0 +1 @@\n+/etc\n",
            "改掉連結指到哪": git.replacingOccurrences(of: "1..2 100644", with: "1..2 120000"),
            "git 那行跟檔頭對不上": git.replacingOccurrences(of: "diff --git a/a.txt b/a.txt", with: "diff --git a/x.txt b/x.txt"),
            "只有 git 那行": "diff --git a/a.txt b/a.txt\nold mode 100644\nnew mode 100755\n",
            "少一半檔頭": "+++ b/a.txt\n" + hunk,
            "行數不對": "--- a/a.txt\n+++ b/a.txt\n@@ -1,9 +1,9 @@\n-a\n+b\n",
            "裸段落後面夾 apply_patch": hunk + "*** Update File: /etc/hosts\n+x\n",
            "裸段落後面夾差異": hunk + "--- /etc/hosts\n+++ /etc/hosts\n" + hunk,
            "裸段落後面夾 git": hunk + "diff --git a/b.txt b/b.txt\n",
            "沒看過的檔頭": v4a + "*** Rewrite File: /etc/hosts\n+x\n*** End Patch\n",
            "搬到別處": "*** Begin Patch\n*** Update File: a.txt\n*** Move to: ../out.txt\n@@\n-y\n+z\n*** End Patch\n",
            "單獨的 CR": v4a + "+x\r*** Update File: /etc/hosts\r+y\n*** End Patch\n",
            "完全看不懂": "隨便一段字",
            "空的": "",
        ]
        for (name, patch) in patches {
            XCTAssertFalse(copilotAutoAllows(copilotEdit(patch, locations: at), in: dir), "整份就是補丁：\(name)")
            XCTAssertFalse(copilotAutoAllows(copilotEdit(["path": "a.txt", "diff": patch]), in: dir), "放在 diff：\(name)")
            for key in ["input", "patch", "changes", "content", "new_str"] {
                XCTAssertFalse(copilotAutoAllows(copilotEdit(["path": "a.txt", "diff": hunk, key: patch]), in: dir), "放在 \(key)：\(name)")
            }
        }
        let calls: [String: [String: Any]] = [
            "別的欄位也可能是路徑": copilotEdit(["path": "a.txt", "diff": hunk, "new_path": "/etc/hosts"]),
            "內容藏在物件裡": copilotEdit(["path": "a.txt", "diff": hunk, "options": ["input": git]]),
            "欄位型別不對": copilotEdit(["path": ["a.txt"], "diff": hunk], locations: at),
            "diff 不是文字": copilotEdit(["path": "a.txt", "diff": [git]]),
            "rawInput 是清單": copilotEdit([["path": "a.txt"]]),
            "沒有 rawInput": ["kind": "edit", "locations": at],
            "最外層有沒看過的欄位": copilotEdit(["path": "a.txt", "diff": hunk]).merging(["content": [["type": "diff", "path": "/etc/hosts"]]]) { $1 },
            "locations 有沒看過的欄位": copilotEdit(["path": "a.txt", "diff": git], locations: [["path": "a.txt", "target": "/etc/hosts"]]),
            "locations 在外面": copilotEdit(["path": "a.txt", "diff": git], locations: [["path": "/etc/hosts"]]),
            "標題有換行": copilotEdit(["path": "a.txt", "diff": hunk]).merging(["title": "x\n*** Update File: /etc/hosts"]) { $1 },
            "裸段落但有兩個位置": copilotEdit(hunk, locations: [["path": "a.txt"], ["path": "b.txt"]]),
            "裸段落沒有位置": copilotEdit(hunk),
            "裸段落，位置在外面": copilotEdit(hunk, locations: [["path": "../a.txt"]]),
            "Copilot 格式，fileName 在外面": copilotEdit(["fileName": "/etc/hosts", "diff": "\ndiff --git a/etc/hosts b/etc/hosts\nindex 0000000..0000000 100644\n--- a/etc/hosts\n+++ b/etc/hosts\n" + hunk]),
            "Copilot 格式，從外面搬進來": copilotEdit(["fileName": root + "/a.txt", "diff": "\ndiff --git a/etc/hosts b\(root)/a.txt\nindex 0000000..0000000 100644\n--- a/etc/hosts\n+++ b\(root)/a.txt\n" + hunk]),
            "Copilot 格式，差異寫的是外面的檔": copilotEdit(["fileName": root + "/a.txt", "diff": "\ndiff --git a/etc/hosts b/etc/hosts\nindex 0000000..0000000 100644\n--- a/etc/hosts\n+++ b/etc/hosts\n" + hunk]),
            "讀外面的檔": ["kind": "read", "rawInput": ["path": "../a.txt"]],
            "搜尋字串塞兩個路徑": ["kind": "search", "rawInput": ["pattern": "x", "paths": "a.txt /etc"]],
        ]
        // 兩種讀法指到不同檔：點名的 b/x 照字面對得上，但一般讀法是 x
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("x"), withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        for (named, old, new) in [("b/x", "a/x", "b/x"), ("w/x", "i/x", "w/x"), ("sub/x", "sub/x", "sub/x"), ("a.txt", "a/etc/hosts", "b/a.txt"), ("a.txt", "a/tmp/x", "b/a.txt")] {
            XCTAssertFalse(copilotAutoAllows(copilotEdit(["path": named, "diff": "--- \(old)\n+++ \(new)\n" + hunk]), in: dir), "\(named)：\(old) → \(new)")
        }
        for patch in ["*** Update File: a.txt\n--- /etc/hosts\n+++ /etc/hosts\n" + hunk, "*** Update File: a.txt\n@@\n-a\n+b\n", v4a, v4a + "--- /etc/hosts\n+++ /etc/hosts\n" + hunk + "*** End Patch\n"] {
            XCTAssertFalse(copilotAutoAllows(copilotEdit(patch), in: dir), "沒包好、或夾著差異檔頭：\(patch)")
        }
        for (old, new) in [("---\t/etc/hosts", "+++\t/etc/hosts"), ("---\t/etc/hosts", "+++ /etc/hosts"), (" --- /etc/hosts", " +++ /etc/hosts")] {
            let patch = v4a + old + "\n" + new + "\n" + hunk + "*** End Patch\n"
            XCTAssertFalse(copilotAutoAllows(copilotEdit(patch), in: dir), "tab 或縮排的檔頭：\(patch)")
        }
        for (name, call) in calls { XCTAssertFalse(copilotAutoAllows(call, in: dir), "要跳核准卡：\(name)") }

        // 只有差異、沒有另外點名：檔頭矛盾、缺一邊、可能是絕對路徑、在外面，都要問
        let alone = [
            "兩邊不同檔": "--- a/a.txt\n+++ b/b.txt\n" + hunk, "沒有 a/ b/": "--- a.txt\n+++ a.txt\n" + hunk, "只有一邊有 b/": "--- a.txt\n+++ b/a.txt\n" + hunk,
            "缺舊檔": "+++ b/a.txt\n" + hunk, "缺新檔": "--- a/a.txt\n" + hunk, "絕對路徑接在 a 後面": "--- a/etc/hosts\n+++ b/etc/hosts\n" + hunk,
            "往上一層": "--- a/../x\n+++ b/../x\n" + hunk, "絕對路徑": "--- a//etc/hosts\n+++ b//etc/hosts\n" + hunk,
            "a/dev/null 不是 /dev/null": "--- a/dev/null\n+++ b/a.txt\n" + hunk, "第二個檔在外面": git + "--- a/../x\n+++ b/../x\n" + hunk,
        ]
        for (name, patch) in alone {
            XCTAssertFalse(copilotAutoAllows(copilotEdit(patch), in: dir), "只有差異：\(name)")
            XCTAssertFalse(copilotAutoAllows(copilotEdit(["diff": patch]), in: dir), "只有 diff：\(name)")
        }
    }

    /// 工作資料夾裡的 dev 是連到外面的連結：a/dev/null 是 dev/null 這個檔，搬出、搬入都動到外面
    func testCopilotAsksWhenDevInWorkspaceLinksOutside() throws {
        let dir = try tempDir(), outside = try tempDir()
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("dev"), withDestinationURL: outside)
        let hunk = "@@ -1 +1 @@\n-old\n+new\n"
        for (name, old, new) in [("搬出來", "a/dev/null", "b/safe.txt"), ("搬進去", "a/safe.txt", "b/dev/null"), ("多一條斜線", "a//dev/null", "b/safe.txt")] {
            for git in ["", "diff --git \(old) \(new)\nindex 1..2 100644\n"] {
                let patch = git + "--- \(old)\n+++ \(new)\n" + hunk
                XCTAssertFalse(copilotAutoAllows(copilotEdit(["path": "safe.txt", "diff": patch]), in: dir), "\(name)，path")
                XCTAssertFalse(copilotAutoAllows(copilotEdit(["fileName": dir.path + "/safe.txt", "diff": patch]), in: dir), "\(name)，fileName")
                XCTAssertFalse(copilotAutoAllows(copilotEdit(patch, locations: [["path": "safe.txt"]]), in: dir), "\(name)，locations")
                XCTAssertFalse(copilotAutoAllows(copilotEdit(patch), in: dir), "\(name)，沒有點名")
            }
        }
    }

    /// 另一側是吻合的絕對路徑時，a/dev/null 可能是「沒有舊檔」，也可能真的是工作資料夾裡的 dev/null：段落有那一側的內容就要問，dev 連到外面也要問
    func testCopilotNeedsEmptySideToTreatDevNullAsMissing() throws {
        for linked in [true, false] {
            let dir = try tempDir(), file = dir.path + "/safe.txt"
            if linked { try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("dev"), withDestinationURL: try tempDir()) }
            func allows(_ old: String, _ new: String, _ hunks: String) -> Bool {
                copilotAutoAllows(copilotEdit(["fileName": file, "diff": "\ndiff --git \(old) \(new)\nindex 0000000..0000000 100644\n--- \(old)\n+++ \(new)\n\(hunks)"], locations: [["path": file]]), in: dir)
            }
            for hunks in ["@@ -1 +1 @@\n-old\n+new\n", "@@ -1,1 +1,2 @@\n same\n+new\n", "@@ -1,1 +1,2 @@\n\n+new\n", "@@ -0,0 +1 @@\n+new\n@@ -5 +6 @@\n-old\n+new\n", ""] {
                XCTAssertFalse(allows("a/dev/null", "b" + file, hunks), "有舊內容（或沒內容），不是新增：\(hunks)")
            }
            for hunks in ["@@ -1 +1 @@\n-old\n+new\n", "@@ -1,2 +1,1 @@\n same\n-old\n", "@@ -1 +0,0 @@\n-old\n@@ -5 +4 @@\n-old\n+new\n", ""] {
                XCTAssertFalse(allows("a" + file, "b/dev/null", hunks), "有新內容（或沒內容），不是刪除：\(hunks)")
            }
            XCTAssertEqual(allows("a/dev/null", "b" + file, "@@ -1,0 +1,1 @@\n+new\n"), !linked, "真的新增：dev 沒有連到外面才放行")
            XCTAssertEqual(allows("a" + file, "b/dev/null", "@@ -1,1 +0,0 @@\n-old\n"), !linked, "真的刪除：dev 沒有連到外面才放行")
        }
    }

    /// 只給檔名、沒說要改什麼：核准卡不給允許，「接受修改」也不能代為允許
    func testCopilotAsksWhenEditHasNoContent() throws {
        let dir = try tempDir(), file = dir.path + "/a.txt", at = [["path": "a.txt"]]
        for raw: Any in [
            ["path": "a.txt"], ["fileName": file], ["path": "a.txt", "diff": ""], [String: Any](), "",
            ["path": "a.txt", "diff": "--- a/a.txt\n+++ b/a.txt\n"], ["path": "a.txt", "diff": "diff --git a/a.txt b/a.txt\nindex 1..2 100644\n--- a/a.txt\n+++ b/a.txt\n"],
            ["fileName": file, "diff": "\ndiff --git a\(file) b\(file)\nindex 0000000..0000000 100644\n--- a\(file)\n+++ b\(file)\n"],
            ["path": "a.txt", "diff": "@@ -0,0 +0,0 @@\n"], "--- a/a.txt\n+++ b/a.txt\n",
            "*** Begin Patch\n*** Update File: a.txt\n*** End Patch\n", "*** Begin Patch\n*** Update File: a.txt\n@@\n same\n*** Update File: b.txt\n@@\n-a\n+b\n*** End Patch\n",
            "*** Begin Patch\n*** Update File: a.txt\n",
            "*** Begin Patch\n*** Delete File: a.txt\n*** End Patch\n", "*** Begin Patch\n*** Add File: a.txt\n*** End Patch\n", "*** Begin Patch\n*** Update File: a.txt\n*** Move to: b.txt\n*** End Patch\n",
            "*** Begin Patch\n*** Update File: a.txt\n*** Move to: b.txt\n@@\n same\n*** End Patch\n", "*** Begin Patch\n*** Update File: a.txt\n@@\n-a\n+b\n*** Delete File: b.txt\n*** End Patch\n",
            "*** Begin Patch\n*** Delete File: b.txt\n*** Update File: a.txt\n@@\n-a\n+b\n*** End Patch\n",
        ] {
            XCTAssertFalse(copilotAutoAllows(copilotEdit(raw), in: dir), "\(raw)")
            XCTAssertFalse(copilotAutoAllows(copilotEdit(raw, locations: at), in: dir), "加上 locations：\(raw)")
        }
        XCTAssertTrue(copilotAutoAllows(["kind": "read", "rawInput": ["path": "a.txt"]], in: dir), "讀檔本來就只有檔名")
    }

    /// 檔頭照字面讀、去掉第一層讀，其中一種經過連到外面的連結就要問；點名用絕對路徑（Copilot 的寫法）也一樣
    func testCopilotChecksEveryReadingOfDiffHeaders() throws {
        let hunk = "@@ -1 +1 @@\n-a\n+b\n"
        for link in ["", "b", "a", "top"] {
            let dir = try tempDir(), file = dir.path + "/safe.txt"
            let top = String(dir.path.dropFirst().prefix { $0 != "/" })
            if !link.isEmpty { try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent(link == "top" ? top : link), withDestinationURL: try tempDir()) }
            let real = copilotEdit(["fileName": file, "diff": "\ndiff --git a\(file) b\(file)\nindex 0000000..0000000 100644\n--- a\(file)\n+++ b\(file)\n\(hunk)\n"], locations: [["path": file]])
            XCTAssertEqual(copilotAutoAllows(real, in: dir), link.isEmpty, "絕對路徑寫法，連結：\(link)")
            for call in [copilotEdit(["path": "safe.txt", "diff": "--- a/safe.txt\n+++ b/safe.txt\n" + hunk]), copilotEdit("--- a/safe.txt\n+++ b/safe.txt\n" + hunk)] {
                XCTAssertEqual(copilotAutoAllows(call, in: dir), link.isEmpty || link == "top", "相對寫法，連結：\(link)")
            }
        }
    }

    /// 建立可執行檔、改權限要問
    func testCopilotAsksWhenFileModeIsExecutableOrChanges() throws {
        let dir = try tempDir(), file = dir.path + "/a.sh", hunk = "@@ -1 +1 @@\n-a\n+b\n", add = "@@ -0,0 +1 @@\n+b\n"
        for diff in ["diff --git a/a.sh b/a.sh\nold mode 100644\nnew mode 100755\n--- a/a.sh\n+++ b/a.sh\n" + hunk, "diff --git a/a.sh b/a.sh\nold mode 100755\nnew mode 100644\n--- a/a.sh\n+++ b/a.sh\n" + hunk,
                     "diff --git a/a.sh b/a.sh\nindex 1..2 100755\n--- a/a.sh\n+++ b/a.sh\n" + hunk, "diff --git a/a.sh b/a.sh\nnew file mode 100755\n--- /dev/null\n+++ b/a.sh\n" + add,
                     "diff --git a/a.sh b/a.sh\ncreate file mode 100755\n--- /dev/null\n+++ b/a.sh\n" + add, hunk + "old mode 100644\nnew mode 100755\n", hunk + "index 1..2 100755\n", "index 1..2\t100755\n--- a/a.sh\n+++ b/a.sh\n" + hunk] {
            XCTAssertFalse(copilotAutoAllows(copilotEdit(["path": "a.sh", "diff": diff]), in: dir), diff)
        }
        XCTAssertFalse(copilotAutoAllows(copilotEdit(["fileName": file, "diff": "\ndiff --git a\(file) b\(file)\ncreate file mode 100755\nindex 0000000..0000000\n--- a/dev/null\n+++ b\(file)\ncopilot:whole-file-v1\n@@ -1,0 +1,1 @@\n+b\n\n"]), in: dir))
    }

    /// true 不是數字、1 不是布林
    func testCopilotAsksWhenBooleanAndNumberAreSwapped() throws {
        let dir = try tempDir()
        for call: [String: Any] in [
            ["kind": "read", "rawInput": ["path": "a.txt", "view_range": [true, false]] as [String: Any]],
            ["kind": "read", "rawInput": ["path": "a.txt", "forceReadLargeFiles": 1] as [String: Any]],
            ["kind": "read", "rawInput": ["path": "a.txt"], "locations": [["path": "a.txt", "line": true] as [String: Any]]],
            ["kind": "search", "rawInput": ["pattern": "x", "head_limit": true] as [String: Any]],
            ["kind": "search", "rawInput": ["pattern": "x", "-n": 1] as [String: Any]],
        ] { XCTAssertFalse(copilotAutoAllows(call, in: dir), "\(call)") }
        XCTAssertTrue(copilotAutoAllows(["kind": "read", "rawInput": ["path": "a.txt", "forceReadLargeFiles": true] as [String: Any],
                                         "locations": [["path": "a.txt", "line": 3] as [String: Any]]], in: dir))
    }

    func testContentSearchListsEveryCRLFHit() throws {
        let dir = try tempDir()
        try Data("needle one\r\nneedle two\r\nother\r\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try Data("needle three\r\n".utf8).write(to: dir.appendingPathComponent("b.txt"))
        let hits = RightPanelSearchForTest.content("needle", root: dir.path)
        XCTAssertEqual(Set(hits), ["a.txt:1:needle one", "a.txt:2:needle two", "b.txt:1:needle three"])
    }

    func testImportedTitleUsesOnlyFirstCRLFLine() {
        XCTAssertEqual(ClaudeSessions.sanitizeTitle("第一行\r\n第二行"), "第一行")
    }

    /// 新程式要用 TextLines；下面這些切的是程式自己寫的、一定是 LF 的輸出（數量也要對，多一處就要看過再登記）
    func testNoNewRawNewlineSplits() throws {
        let allowed: [String: (count: Int, why: String)] = [
            "Activity.swift": (1, "git status --porcelain"),
            "CarrySummary.swift": (2, "jsonl；指令輸出找一行"),
            "ChatGraph.swift": (1, "jsonl"),
            "ChatInputBar.swift": (1, "自己寫的 drop.log"),
            "ChatPane.swift": (1, "錯誤訊息尾巴"),
            "CodeLab.swift": (3, "編譯器訊息第一行"),
            "CodexBridge.swift": (1, "jsonl"),
            "ColabMonitor.swift": (1, "colab usage"),
            "CommanderTeam.swift": (1, "jsonl"),
            "CommanderWorktree.swift": (1, "git worktree --porcelain"),
            "Feedback.swift": (1, "自己寫的紀錄"),
            "Handoff.swift": (1, "claude 的 stderr"),
            "LocalBridge.swift": (3, "模型伺服器紀錄尾巴"),
            "ModelCarry.swift": (1, "jsonl"),
            "RightPanelSupport.swift": (3, "lsof；git status；git worktree"),
            "RunningActivityProgress.swift": (1, "heavy-lock 寫的鎖資訊"),
            "SprintCheck.swift": (1, "jsonl"),
            "Transcripts.swift": (1, "jsonl"),
            "UnattendedMode.swift": (1, "自測的文字"),
            "Usage.swift": (2, "自己組的說明；agy usage"),
        ]
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Workbench")
        let re = try NSRegularExpression(pattern: #"split\(\s*separator:\s*(?:Character\()?"\\n""#)
        var found: [String: Int] = [:]
        for f in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) where f.pathExtension == "swift" && f.lastPathComponent != "TestHarness.swift" {
            let n = try String(contentsOf: f, encoding: .utf8).textLines()
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") && !$0.contains("unicodeScalars.split") }
                .reduce(0) { $0 + re.numberOfMatches(in: String($1), range: NSRange(location: 0, length: String($1).utf16.count)) }
            if n > 0 { found[f.lastPathComponent] = n }
        }
        XCTAssertEqual(found, allowed.mapValues(\.count), "切行請改用 textLines()；確定只會是 LF 才登記到上面的清單")
    }

    // MARK: 3. 停止指令

    private func bashBridge(_ dir: URL, command: String, onEmit: @escaping ([String: Any]) -> Void) throws -> LocalBridge {
        let b = LocalBridge(session: UUID(), directory: dir.path, model: Self.model, transcriptURL: dir.appendingPathComponent("t.jsonl"))
        b.mode = "bypassPermissions"
        let settings = dir.appendingPathComponent("settings.json")
        try Data("{}".utf8).write(to: settings)
        b.toolGateUserSettingsPath = settings.path
        b.externalBaseURLProvider = { URL(string: ExternalModelServer.defaultBaseURL) }
        b.ensureExternalServer = { _, done in done(nil); return UUID() }
        b.emit = onEmit
        let args = String(decoding: try JSONSerialization.data(withJSONObject: ["command": command]), as: UTF8.self)
        b.sseFactory = { _, _, onEvent, onDone in
            onEvent(["choices": [["delta": ["tool_calls": [["index": 0, "id": "call_1", "type": "function",
                                                            "function": ["name": "Bash", "arguments": args]]]],
                                  "finish_reason": "tool_calls"]]])
            onDone(nil)
            return nil
        }
        b.outgoing(["type": "user", "uuid": UUID().uuidString.lowercased(), "message": ["role": "user", "content": "跑"]])
        return b
    }

    /// 不理會 SIGTERM 的程式，把自己的 pid 寫進檔案
    private func stubborn(_ pidFile: URL) -> String {
        "/bin/sh -c 'trap \"\" TERM; echo $$ > \"\(pidFile.path)\"; while :; do sleep 0.2; done'; echo done"
    }

    func testInterruptReportsStoppedOnlyAfterStubbornChildIsGone() throws {
        let dir = try tempDir()
        let pidFile = dir.appendingPathComponent("pid")
        var childPID: pid_t = 0
        var aliveWhenReported: Bool?
        var results = 0
        let bridge = try bashBridge(dir, command: stubborn(pidFile)) { [unowned self] o in
            guard o["type"] as? String == "result" else { return }
            results += 1
            if aliveWhenReported == nil { aliveWhenReported = self.alive(childPID) }
        }
        childPID = try XCTUnwrap(readPID(pidFile))
        // 不相干、自己開的另一個程序群組：不得被波及
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep"); other.arguments = ["30"]
        try other.run(); XCTAssertTrue(owned.track(other.processIdentifier))

        let t0 = Date()
        bridge.interrupt()
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.3, "按停止不能卡住主執行緒")
        bridge.interrupt()      // 連按兩下：不能提早說停了
        XCTAssertTrue(spin(10) { aliveWhenReported != nil }, "停好後要回報")
        XCTAssertEqual(aliveWhenReported, false, "寫「已停止」時子程序還活著")
        spin(0.5) { false }
        XCTAssertEqual(results, 1, "只回報一次")
        XCTAssertTrue(other.isRunning, "不是這個指令開的程序不得被停")
    }

    func testCloseKillsStubbornChild() throws {
        let dir = try tempDir()
        let pidFile = dir.appendingPathComponent("pid")
        let bridge = try bashBridge(dir, command: stubborn(pidFile)) { _ in }
        let pid = try XCTUnwrap(readPID(pidFile))
        bridge.close()
        XCTAssertTrue(spin(10) { !self.alive(pid) }, "關格子後子程序仍在")
    }

    func testTimeoutKillsStubbornChildBeforeReturning() throws {
        let dir = try tempDir()
        let pidFile = dir.appendingPathComponent("pid")
        LocalBridge.bashTimeout = 1.5
        let r = runBash(stubborn(pidFile), dir: dir.path)
        let pid = try XCTUnwrap(readPID(pidFile))
        XCTAssertFalse(alive(pid), "逾時回報時子程序還活著")
        XCTAssertFalse(r.ok)
    }

    /// 正常結束的指令留下的背景程序照舊不動（例如 `npm run dev &`）
    func testNormalExitLeavesBackgroundJobAlone() throws {
        let dir = try tempDir()
        let pidFile = dir.appendingPathComponent("pid")
        let run = LocalShellRun()
        let r = LocalBridge.bashDetailed("sleep 30 & echo $! > '\(pidFile.path)'; echo hi", dir: dir.path, run: run, keepTail: false)
        XCTAssertTrue(r.ok)
        let pid = try XCTUnwrap(readPID(pidFile, group: run.process.processIdentifier))
        spin(0.5) { false }
        XCTAssertTrue(alive(pid))
    }

    private func runBash(_ command: String, dir: String) -> (text: String, ok: Bool) {
        let r = LocalBridge.bashDetailed(command, dir: dir, run: LocalShellRun(), keepTail: false)
        return (r.shown, r.ok)
    }

    /// 排進背景、還沒真的啟動的瞬間按停止：指令不能照樣跑起來
    func testStopBeforeLaunchPreventsCommand() throws {
        let dir = try tempDir()
        let mark = dir.appendingPathComponent("ran")
        let run = LocalShellRun()
        run.requestStop()       // 只設旗標、還沒輪到背景的 stop()：這時啟動工作先跑到也不能執行
        let r = LocalBridge.bashDetailed("touch '\(mark.path)'", dir: dir.path, run: run, keepTail: false)
        XCTAssertFalse(r.ok)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mark.path))
    }

    /// 按了停止、還沒真的送訊號，外層 zsh 就自己結束了：同一組的子程序也要停掉才算停好
    func testStopAfterShellExitedStillStopsItsChildren() throws {
        let dir = try tempDir()
        let pidFile = dir.appendingPathComponent("pid")
        let run = LocalShellRun()
        var result: (shown: String, model: String?, ok: Bool)?
        DispatchQueue.global().async {
            let r = LocalBridge.bashDetailed("sleep 30 & echo $! > '\(pidFile.path)'; sleep 1", dir: dir.path, run: run, keepTail: false)
            DispatchQueue.main.async { result = r }
        }
        let pid = try XCTUnwrap(readPID(pidFile))
        run.requestStop()       // 只設旗標；背景的 stop() 還沒輪到
        XCTAssertTrue(spin(10) { result != nil })
        XCTAssertFalse(run.process.isRunning)
        XCTAssertFalse(alive(pid), "回報停止時子程序還活著")
        XCTAssertTrue(run.stop())
    }

    /// 同一個群組號碼、但證明不了是自己開的：不送訊號，也不能說停好了
    func testStopNeverSignalsGroupItCannotProveIsOurs() throws {
        let dir = try tempDir()
        let pidFile = dir.appendingPathComponent("pid")
        let run = LocalShellRun()
        run.process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        run.process.arguments = ["-c", "( sleep 0.6; sleep 30 & echo $! > '\(pidFile.path)' ) &"]     // zsh 結束時在組裡的那一層隨後也結束，剩下的是後來才出現的
        var signals: [Int32] = []
        run.signalForTest = { signals.append($0) }
        XCTAssertTrue(try run.launch())
        run.process.waitUntilExit()
        let pid = try XCTUnwrap(readPID(pidFile, group: run.process.processIdentifier))
        XCTAssertTrue(spin(3) { ProcessIdentity.members(ofGroup: run.process.processIdentifier).map(\.pid) == [pid] })
        XCTAssertFalse(run.stop(), "還有程序在跑，不能說停好了")
        XCTAssertEqual(signals, [])
        LocalShellRun.terminateAllForAppExit()
        XCTAssertEqual(signals, [], "stop() 拒絕過的，退出 App 時也不能送")
        XCTAssertTrue(alive(pid))
    }

    /// 連 SIGKILL 都停不掉（用假的送訊號模擬）：等待有上限、算失敗、寫明可能還在跑
    func testUnkillableCommandIsReportedAndDoesNotHang() throws {
        let dir = try tempDir()
        let pidFile = dir.appendingPathComponent("pid")
        let run = LocalShellRun()
        run.killGrace = 0.2; run.killWait = 0.2
        var signals: [Int32] = []
        run.signalForTest = { signals.append($0) }
        LocalBridge.bashTimeout = 1.5
        var result: (shown: String, model: String?, ok: Bool)?
        let command = "echo $$ > '\(pidFile.path)'; exec sleep 30"
        DispatchQueue.global().async {
            let r = LocalBridge.bashDetailed(command, dir: dir.path, run: run, keepTail: false)
            DispatchQueue.main.async { result = r }
        }
        XCTAssertNotNil(readPID(pidFile))
        XCTAssertTrue(spin(8) { result != nil }, "停不掉時不能一直等")
        XCTAssertEqual(result?.ok, false)
        XCTAssertTrue(result?.shown.contains("停不掉") == true, result?.shown ?? "")
        XCTAssertEqual(signals, [SIGTERM, SIGKILL])
        run.signalForTest = nil
    }

    func testProcessIdentityRefusesEndedOrForeignProcess() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep"); p.arguments = ["30"]
        try p.run()
        let id = try XCTUnwrap(ProcessIdentity(p.processIdentifier))
        XCTAssertTrue(id.isAlive && OwnedProcesses.isDescendant(p.processIdentifier))
        XCTAssertTrue(id.signal(SIGKILL))
        p.waitUntilExit()
        XCTAssertFalse(id.isAlive)
        XCTAssertFalse(id.signal(SIGKILL), "已經結束的不再送訊號")
        XCTAssertFalse(OwnedProcesses.isDescendant(getppid()), "不是測試開的程序不能登記")
    }

    /// 結束 App：背景的補殺來不及跑，離開前就要收掉
    func testAppExitKillsStubbornChild() throws {
        let dir = try tempDir()
        let pidFile = dir.appendingPathComponent("pid")
        let command = stubborn(pidFile)
        DispatchQueue.global().async { _ = LocalBridge.bashDetailed(command, dir: dir.path, run: LocalShellRun(), keepTail: false) }
        let pid = try XCTUnwrap(readPID(pidFile))
        LocalShellRun.terminateAllForAppExit()
        XCTAssertTrue(spin(1) { !self.alive(pid) })
    }

    // MARK: 4. 關 Session 不得刪掉總指揮

    private func commanderStore() throws -> (Store, commander: UUID, plain: UUID, chief: UUID, group: UUID) {
        let store = Store(directory: try tempDir())
        let g = ConvGroup(name: "專案組")
        let p = Project(name: "p", path: try tempDir().path, groupID: g.id)
        var c = Conversation(projectID: p.id, title: "甲總指揮")
        c.groupID = g.id
        store.groups.append(g); store.projects.append(p); store.conversations.append(c)
        let w = WindowLayout(name: "1", root: .leaf(c.id), focused: c.id)
        var s = SessionLayout(name: "甲", windows: [w], current: w.id)
        s.groups = [g.id]; s.chief = c.id; s.nameColor = "blue"
        let plain = SessionLayout(name: "一般", windows: [WindowLayout(name: "1")])
        store.sessions = [s, plain]
        store.selectSession(s.id)
        return (store, s.id, plain.id, c.id, g.id)
    }

    func testCloseSessionRefusesCommander() throws {
        let saved = Store.closed; defer { Store.closed = saved }
        let (store, commander, plain, _, _) = try commanderStore()
        store.closeSession()
        XCTAssertTrue(store.sessions.contains { $0.id == commander }, "「關掉這個 Session」把整個總指揮刪掉了")
        store.selectSession(plain)
        store.closeSession()
        XCTAssertFalse(store.sessions.contains { $0.id == plain }, "一般 Session 照舊關得掉")
    }

    func testDeletedCommanderCanBeRestored() throws {
        let saved = Store.closed; defer { Store.closed = saved }
        Store.closed = []
        let (store, commander, plain, chief, group) = try commanderStore()
        let before = try XCTUnwrap(store.sessions.first { $0.id == commander })
        let prompt = store.sessionRemovalPrompt(before)
        XCTAssertTrue(prompt.title.contains("總指揮") && prompt.info.contains("⌘ ⇧ T"), "\(prompt)")
        store.removeSession(commander)
        XCTAssertFalse(store.sessions.contains { $0.id == commander })
        XCTAssertNotNil(store.conversation(chief)); XCTAssertTrue(store.groups.contains { $0.id == group })
        XCTAssertTrue(store.reopenClosedWindow())
        XCTAssertEqual(store.sessions.first, before, "名稱、分組、總指揮聊天室、顏色、分頁和位置都要回來")
        XCTAssertEqual(store.currentSession, commander)
        XCTAssertFalse(store.sessionRemovalPrompt(try XCTUnwrap(store.sessions.first { $0.id == plain })).info.contains("⌘ ⇧ T"))
    }

    /// 復原時不搶別人的：分組已歸別的總指揮、聊天室已擺到別處
    func testRestoredCommanderDoesNotStealGroupsOrChats() throws {
        let saved = Store.closed; defer { Store.closed = saved }
        Store.closed = []
        let (store, commander, _, chief, group) = try commanderStore()
        store.deleteCommander(commander)
        var other = SessionLayout(name: "乙", windows: [WindowLayout(name: "1", root: .leaf(chief), focused: chief)])
        other.groups = [group]
        store.sessions.append(other)
        XCTAssertTrue(store.reopenClosedWindow())
        let back = try XCTUnwrap(store.sessions.first { $0.id == commander })
        XCTAssertEqual(back.groups, [])
        XCTAssertNil(back.chief, "指定的聊天室已歸乙管，甲不能再掛著它")
        XCTAssertFalse(back.windows.contains { $0.root?.contains(chief) == true })
        XCTAssertFalse(back.windows.isEmpty)
        XCTAssertEqual(store.sessions.first { $0.id == other.id }?.groups, [group])
    }

    func testDeletedCommanderSurvivesManyOtherCloses() throws {
        let saved = Store.closed; defer { Store.closed = saved }
        Store.closed = []
        let (store, commander, plain, _, _) = try commanderStore()
        store.deleteCommander(commander)
        for i in 0..<30 {
            Store.closed.append(.window(session: plain, index: 0, window: WindowLayout(name: "\(i)"), placeholder: nil))
            Store.trimClosed()
        }
        XCTAssertEqual(Store.closed.count, 21, "一般紀錄照舊最多 20 個")
        while !store.sessions.contains(where: { $0.id == commander }), store.reopenClosedWindow() {}
        XCTAssertTrue(store.sessions.contains { $0.id == commander }, "關了 30 個分頁後總指揮找不回來")
    }

    /// 接管者照實際歸屬：上層另有總指揮就歸上層，沒有才歸兜底；刪掉後底下的區在接管者那邊看得到
    func testRemovalPromptNamesRealSuccessorAndAreasStayVisible() throws {
        let saved = Store.closed; defer { Store.closed = saved }
        let store = Store(directory: try tempDir())
        let top = ConvGroup(name: "上層"), mid = ConvGroup(name: "中層", parentID: top.id), area = ConvGroup(name: "研究區", parentID: mid.id)
        let alone = ConvGroup(name: "獨立"), aloneArea = ConvGroup(name: "獨立的區", parentID: alone.id), first = ConvGroup(name: "甲組")
        store.groups += [first, top, mid, area, alone, aloneArea]
        func commander(_ name: String, _ g: [UUID]) -> SessionLayout {
            var s = SessionLayout(name: name, windows: [WindowLayout(name: "1")]); s.groups = g; return s
        }
        let fallback = commander("兜底", [first.id]), upper = commander("上層總指揮", [top.id])
        let nested = commander("巢狀", [mid.id]), lone = commander("獨立總指揮", [alone.id])
        store.sessions = [fallback, upper, nested, lone]
        XCTAssertTrue(store.sessionRemovalPrompt(nested).info.contains("「上層總指揮」"), store.sessionRemovalPrompt(nested).info)
        XCTAssertTrue(store.sessionRemovalPrompt(lone).info.contains("「兜底」"), store.sessionRemovalPrompt(lone).info)
        store.deleteCommander(nested.id); store.deleteCommander(lone.id)
        XCTAssertTrue(store.allAreaNodes(upper).contains { $0.group.id == area.id })
        XCTAssertTrue(store.allAreaNodes(fallback).contains { $0.group.id == aloneArea.id }, "聊天室歸兜底的總指揮，區卻列不出來")
        XCTAssertFalse(store.allAreaNodes(fallback).contains { $0.group.id == area.id })
    }

    // MARK: 5. 金鑰測試：分清楚沒設定與被拒絕、不卡主執行緒

    private func keyTest(_ status: Int32, value: String? = nil, delay: TimeInterval = 0) -> (message: String, onMain: Bool?, blocked: TimeInterval) {
        var onMain: Bool?, message: String?
        KeyVault.reader = { _ in onMain = Thread.isMainThread; Thread.sleep(forTimeInterval: delay); return (status, value) }
        let svc = KeyService(id: "audit", name: "測試", signup: "", modelsURL: "http://127.0.0.1:1/models", note: "")
        let t0 = Date()
        KeyVault.test(svc) { m in DispatchQueue.main.async { message = m } }
        let blocked = Date().timeIntervalSince(t0)
        spin { message != nil }
        return (message ?? "（沒有回應）", onMain, blocked)
    }

    func testKeyTestTellsDeniedFromMissing() {
        let missing = keyTest(errSecItemNotFound), denied = keyTest(-128, delay: 0.6), failed = keyTest(-50)
        XCTAssertEqual(missing.message, "還沒有設定金鑰")
        XCTAssertTrue(denied.message.contains("拒絕"), "實際：\(denied.message)")
        XCTAssertTrue(failed.message.contains("-50"), "實際：\(failed.message)")
        XCTAssertEqual(denied.onMain, false, "授權框開著時會卡住畫面")
        XCTAssertLessThan(denied.blocked, 0.3)
        let ok = keyTest(errSecSuccess, value: "dummy")
        XCTAssertTrue(ok.message.contains("連不上"), "讀得到就要真的去連：\(ok.message)")
    }

    /// 假的鑰匙圈：queryStatus 不是 nil 時查詢一律回這個錯
    private final class FakeKeychain {
        var items: [String: [String: Any]] = [:]
        var queryStatus: Int32?
        var writes = 0
        func install() {
            func id(_ q: [String: Any]) -> String { q[kSecAttrService as String] as? String ?? "" }
            KeyVault.testStore = KeyVault.KeychainStore(
                copyAttributes: { q in
                    if let s = self.queryStatus { return (s, nil) }
                    return self.items[id(q)].map { (errSecSuccess, $0) } ?? (errSecItemNotFound, nil)
                },
                add: { q in
                    if self.items[id(q)] != nil { return errSecDuplicateItem }
                    self.items[id(q)] = q; self.writes += 1; return errSecSuccess
                },
                update: { q, v in
                    guard let old = self.items[id(q)] else { return errSecItemNotFound }
                    self.items[id(q)] = old.merging(v) { $1 }; self.writes += 1; return errSecSuccess
                })
        }
        func key(_ service: String) -> String? { (items[service]?[kSecValueData as String] as? Data).map { String(decoding: $0, as: UTF8.self) } }
    }

    func testFailedLookupNeverOverwritesExistingKey() {
        let chain = FakeKeychain(); chain.install()
        let service = KeyVault.customService(named: "My Service")
        XCTAssertNil(KeyVault.set(service: service, key: "old-key-1234", name: "My Service", overwrite: false))
        XCTAssertEqual(KeyVault.presence(service: service), .present(last4: "1234", name: "My Service"))

        for status in [errSecInteractionNotAllowed, errSecAuthFailed, errSecNotAvailable, Int32(-50)] {
            chain.queryStatus = status
            XCTAssertEqual(KeyVault.presence(service: service), .unknown(status))
            XCTAssertThrowsError(try KeyVault.exists(service: service), "查不到不等於沒有")
            var asked = false
            let r = KeyVaultPaste.save("new-key-5678", service: service, confirmOverwrite: { _ in asked = true; return true })
            XCTAssertNil(r.placeholder); XCTAssertTrue(r.error?.contains("\(status)") == true, r.error ?? "")
            XCTAssertFalse(asked)
        }
        chain.queryStatus = nil
        XCTAssertEqual(chain.key(service), "old-key-1234")
        XCTAssertEqual(chain.writes, 1)
    }

    /// 查的時候沒有、寫的時候已經有了（或當時沒問過使用者）：只准新增，不會蓋掉
    func testWriteWithoutConsentOnlyAdds() {
        let chain = FakeKeychain(); chain.install()
        let service = KeyVault.service("openai")
        XCTAssertNil(KeyVault.set(service: service, key: "old-key-1234", name: nil, overwrite: false))
        XCTAssertNotNil(KeyVault.set(service: service, key: "new-key-5678", name: nil, overwrite: false))
        XCTAssertEqual(chain.key(service), "old-key-1234")
        XCTAssertNil(KeyVault.set(service: service, key: "new-key-5678", name: nil, overwrite: true), "使用者同意後照舊換得掉")
        XCTAssertEqual(chain.key(service), "new-key-5678")
        let r = KeyVaultPaste.save("third-key-9999", service: service, confirmOverwrite: { _ in true })
        XCTAssertNil(r.error); XCTAssertEqual(chain.key(service), "third-key-9999")
    }

    func testKeyProbeHeadersAndPublicLists() throws {
        let url = URL(string: "https://example.invalid")!
        let google = try XCTUnwrap(KeyService.find("google")), groq = try XCTUnwrap(KeyService.find("groq")), nvidia = try XCTUnwrap(KeyService.find("nvidia"))
        let g = KeyVault.probeRequest(google, key: "k", url: url)
        XCTAssertNil(g.value(forHTTPHeaderField: "Authorization"), "Google 收到 Bearer 會先當 OAuth，正確的金鑰也回 401")
        XCTAssertEqual(g.value(forHTTPHeaderField: "x-goog-api-key"), "k")
        XCTAssertEqual(KeyVault.probeRequest(groq, key: "k", url: url).value(forHTTPHeaderField: "Authorization"), "Bearer k")
        XCTAssertTrue(KeyVault.probeMessage(nvidia, code: 200, count: 3).contains("沒辦法確認"))
        XCTAssertEqual(KeyVault.probeMessage(groq, code: 200, count: 3), "HTTP 200，3 個模型")
        XCTAssertEqual(KeyVault.probeMessage(nvidia, code: 401, count: nil), "HTTP 401")
    }

    // MARK: 6. Gemini 匯出：慢與多

    /// 照正式的迴圈跑，時間用假的：每批 perBatch 則、要 loadMs 才載入
    private func simulateLoad(total: Int, perBatch: Int, loadMs: Double, spinner: Bool = false) throws -> (count: Int, complete: Bool?, seconds: Double) {
        let ctx = try XCTUnwrap(JSContext())
        var problem: String?
        ctx.exceptionHandler = { _, e in problem = e?.toString() }
        ctx.evaluateScript(GeminiExport.loadOlderJS)
        ctx.evaluateScript("""
        var t = 0, n = \(perBatch), pending = null, out = null;
        function tick() { if (pending !== null && t >= pending) { n = Math.min(\(total), n + \(perBatch)); pending = null; } }
        loadOlder({
          top: () => { if (pending === null && n < \(total)) pending = t + \(loadMs); },
          count: () => n, height: () => n * 100, busy: () => \(spinner) && pending !== null,
          sleep: async ms => { t += ms; tick(); }, now: () => t
        }).then(r => { out = r || {}; });
        """)
        XCTAssertNil(problem)
        let out = try XCTUnwrap(ctx.objectForKeyedSubscript("out"))
        XCTAssertFalse(out.isNull, "迴圈沒有結束")
        let c = out.forProperty("complete")
        return (Int(ctx.objectForKeyedSubscript("n").toInt32()), c?.isBoolean == true ? c?.toBool() : nil,
                ctx.objectForKeyedSubscript("t").toDouble() / 1000)
    }

    func testExportLoadsSlowAndLongConversations() throws {
        let slow = try simulateLoad(total: 210, perBatch: 20, loadMs: 2000)
        XCTAssertEqual(slow.count, 210); XCTAssertEqual(slow.complete, true)
        let long = try simulateLoad(total: 1210, perBatch: 10, loadMs: 500)
        XCTAssertEqual(long.count, 1210); XCTAssertEqual(long.complete, true)
        let slowWithSpinner = try simulateLoad(total: 60, perBatch: 20, loadMs: 15000, spinner: true)
        XCTAssertEqual(slowWithSpinner.count, 60); XCTAssertEqual(slowWithSpinner.complete, true)
        let short = try simulateLoad(total: 4, perBatch: 4, loadMs: 0)
        XCTAssertLessThan(short.seconds, 10, "短對話不要等太久")
    }

    func testExportSaysIncompleteWhenItGivesUp() throws {
        let stuck = try simulateLoad(total: 60, perBatch: 20, loadMs: 1e12, spinner: true)
        XCTAssertEqual(stuck.complete, false, "還在轉圈就放棄時要標「可能不完整」")
        let endless = try simulateLoad(total: 10_000_000, perBatch: 10, loadMs: 100)
        XCTAssertEqual(endless.complete, false)
    }

    /// 整份匯出腳本在真的 WebView 裡跑一次（假頁面：捲到頂才載入一批，每批 2.2 秒，載入時有轉圈）。
    /// 沒放進視窗的網頁計時器會被系統放慢到每秒一次，所以頁面做得很小
    func testExportScriptLoadsWholeFakePage() throws {
        let html = """
        <div id="s" style="height:300px;overflow-y:auto"><div id="spin" role="progressbar" style="height:10px;display:none">…</div><div id="log"></div></div>
        <script>
        let next = 5, busy = false;
        const s = document.getElementById('s'), log = document.getElementById('log'), spin = document.getElementById('spin');
        function batch() {
          let h = '';
          for (let i = Math.max(1, next); i <= next; i++) h += '<user-query><div style="height:200px">問' + i + '</div></user-query><model-response><div style="height:200px">答' + i + '</div></model-response>';
          next -= 1; log.insertAdjacentHTML('afterbegin', h);
        }
        batch(); s.scrollTop = s.scrollHeight;
        s.addEventListener('scroll', () => {
          if (s.scrollTop > 5 || busy || next <= 0) return;
          busy = true; spin.style.display = 'block';
          setTimeout(() => { batch(); busy = false; spin.style.display = 'none'; s.scrollTop = 200; }, 2200);
        });
        </script>
        """
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        web.loadHTMLString(html, baseURL: nil)
        XCTAssertTrue(spin(10) { !web.isLoading })
        var got: [String: Any]?, failure: Error?
        Task { @MainActor in
            do { got = try await web.callAsyncJavaScript(GeminiExport.collectJS, arguments: [:], in: nil, contentWorld: .page) as? [String: Any] ?? [:] }
            catch { failure = error }
        }
        XCTAssertTrue(spin(120) { got != nil || failure != nil })
        XCTAssertNil(failure)
        XCTAssertEqual((got?["turns"] as? [[String: Any]])?.count, 5, "要捲四次、每次載一批才會全部出現")
        XCTAssertEqual((got?["load"] as? [String: Any])?["complete"] as? Bool, true, "\(got?["load"] ?? "")")
    }

    func testMarkdownMarksIncompleteExport() {
        func md(_ gaps: [String]) -> String { GeminiExport.markdown(title: "t", url: "u", turns: [], imgs: [], paths: [:], gaps: gaps) }
        XCTAssertTrue(md(["原因甲"]).prefix(80).contains("可能不完整") && md(["原因甲"]).contains("> - 原因甲"))
        XCTAssertFalse(md([]).contains("可能不完整"))
    }

    /// 網頁改版、只剩一邊的標籤認得：不能當成完整
    func testOneSidedTurnsAreMarkedIncomplete() {
        func turn(_ q: String, _ a: String?) -> [String: Any] {
            ["user": ["text": q, "files": [String](), "images": [Int]()], "model": a.map { ["md": $0] as Any } ?? NSNull()]
        }
        let ok: [String: Any] = ["complete": true, "rendered": true]
        XCTAssertEqual(GeminiExport.gaps(load: ok, turns: [turn("問", "答"), turn("問", "答")]), [])
        XCTAssertEqual(GeminiExport.gaps(load: ok, turns: [turn("問", nil), turn("問", "答")]).count, 1, "有提問沒回答")
        XCTAssertEqual(GeminiExport.gaps(load: ok, turns: [turn("", "答")]).count, 1, "有回答沒提問")
        XCTAssertEqual(GeminiExport.gaps(load: ok, turns: [turn("問", " ")]).count, 1, "元素在、內容是空的")
        let onlyImage: [String: Any] = ["user": ["text": "", "files": [String](), "images": [0]], "model": ["md": "答"]]
        XCTAssertEqual(GeminiExport.gaps(load: ok, turns: [onlyImage]), [], "只傳圖的提問是正常的")
        XCTAssertEqual(GeminiExport.gaps(load: ["complete": false, "rendered": false], turns: [turn("問", "答")]).count, 2)
        XCTAssertEqual(GeminiExport.gaps(load: [:], turns: [turn("問", "答")]).count, 1, "沒回報就當成沒載完")
    }

    /// 匯出各層的上限：工作 < 伺服器 < codenv-browser
    func testExportTimeLimitsAreOrderedAcrossLayers() throws {
        XCTAssertLessThan(GeminiExport.Limit.load, GeminiExport.Limit.render)
        XCTAssertLessThan(GeminiExport.Limit.render, GeminiExport.Limit.images)
        XCTAssertLessThan(GeminiExport.Limit.images + 90, GeminiExport.Limit.server, "最後一批圖最多再 90 秒")
        XCTAssertTrue(GeminiExport.loadOlderJS.contains("LIMIT = \(GeminiExport.Limit.load * 1000);"))
        let cli = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/codenv-browser")
        let line = try XCTUnwrap(try String(contentsOf: cli, encoding: .utf8).textLines().first { $0.hasPrefix("EXPORT_TIMEOUT = ") })
        let seconds = try XCTUnwrap(Int(line.dropFirst("EXPORT_TIMEOUT = ".count).prefix { $0.isNumber }))
        XCTAssertGreaterThan(seconds, GeminiExport.Limit.server)
    }

    func testExportTimeoutStillReportsFolder() {
        let p = GeminiExport.Progress()
        XCTAssertEqual(GeminiExport.timeoutReply(p)["ok"] as? Bool, false)
        p.started(URL(fileURLWithPath: "/tmp/x"), turns: 7)
        let r = GeminiExport.timeoutReply(p)
        XCTAssertEqual(r["ok"] as? Bool, true)
        XCTAssertEqual(r["folder"] as? String, "/tmp/x")
        XCTAssertEqual(r["incomplete"] as? Bool, true)
        XCTAssertEqual((r["gaps"] as? [String])?.isEmpty, false)
    }

    // MARK: 7. 自訂金鑰名稱

    func testCustomKeyNamesDoNotCollide() {
        let names = ["學校信箱", "工作用", "家教網站", "智譜 API", "月之暗面 API"]
        XCTAssertEqual(Set(names.map(KeyVault.customService(named:))).count, names.count,
                       "不同名稱存到同一格：\(names.map(KeyVault.customService(named:)))")
        // 期待值是另外算好的（SHA-256 前 4 個位元組），名稱規則一變這裡就要失敗：已經存的金鑰靠它找回來
        XCTAssertEqual(KeyVault.customService(named: " 學校信箱 "), KeyVault.prefix + "other-key-26a8eace")
        XCTAssertEqual(KeyVault.customService(named: "智譜 API"), KeyVault.prefix + "other-api-58fb4147")
        XCTAssertEqual(KeyVault.customService(named: "My Cool 服務!"), KeyVault.prefix + "other-my-cool-ea763e16")
    }

    func testCustomKeyNameIsStoredForDisplay() {
        XCTAssertEqual(KeyVault.displayName(from: KeyVault.nameAttributes(" 學校信箱 ")), "學校信箱")
        XCTAssertNil(KeyVault.displayName(from: [:]), "舊版存的沒有記名字")
        XCTAssertTrue(KeyVault.nameAttributes(nil).isEmpty, "換一把金鑰時不清掉原本的名字")
    }

    func testCustomKeyASCIINamesKeepOldRule() {
        XCTAssertEqual(KeyVault.customService(named: "My Service"), KeyVault.prefix + "other-my-service")
        XCTAssertEqual(KeyVault.customService(named: "my-service"), KeyVault.prefix + "other-my-service")
    }

    // MARK: 8. 掛件框標題列：核對拖進來的是什麼

    func testBundleDropIgnoresForeignText() {
        let id = UUID()
        var got: [UUID] = []
        ReorderDrop.dragging = (id, Date())
        _ = ReorderDrop.acceptIntoBundle([NSItemProvider(object: "別的 App 拖來的文字" as NSString)]) { got.append($0) }
        spin(0.6) { !got.isEmpty }
        XCTAssertEqual(got, [], "之前拖過的聊天室被搬進框了")
        ReorderDrop.dragging = (id, Date())
        XCTAssertTrue(ReorderDrop.acceptIntoBundle([NSItemProvider(object: (DropOverlay.prefix + id.uuidString) as NSString)]) { got.append($0) })
        spin { !got.isEmpty }
        XCTAssertEqual(got, [id])
    }

    // MARK: 9. 獨立視窗全螢幕時不存大小

    private final class FakeWindow: NSWindow {
        var full = false
        override var isVisible: Bool { true }
        override var styleMask: NSWindow.StyleMask {
            get { full ? super.styleMask.union(.fullScreen) : super.styleMask }
            set { super.styleMask = newValue }
        }
    }

    func testDetachedWindowDoesNotSaveFullScreenFrame() throws {
        let store = Store(directory: try tempDir())
        var w = WindowLayout(name: "1"); w.detached = true; w.detachedFrame = [10, 20, 700, 500]
        store.sessions = [SessionLayout(name: "s", windows: [WindowLayout(name: "2"), w])]
        let ctl = DetachedWindowController(store: store, workspace: Workspace(store: store, theme: makeTestTheme()), windowID: w.id, at: .zero)
        let real = ctl.window
        let fake = FakeWindow(contentRect: NSRect(x: 0, y: 0, width: 1512, height: 900), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        fake.isReleasedWhenClosed = false
        ctl.window = fake
        func frame() -> [Double]? { store.sessions[0].windows.first { $0.id == w.id }?.detachedFrame }
        fake.full = true
        ctl.saveFrameNow()
        XCTAssertEqual(frame(), [10, 20, 700, 500], "全螢幕的大小蓋掉了原本的大小")
        fake.full = false
        ctl.saveFrameNow()
        XCTAssertNotEqual(frame(), [10, 20, 700, 500], "一般狀態照舊會存")
        ctl.window = real
    }
}

private enum RightPanelSearchForTest {
    static func content(_ q: String, root: String) -> [String] {
        FileSearchModel.contentSearch(q, root: root, cancel: RPCancel()).0.map { "\($0.rel):\($0.line ?? 0):\($0.text ?? "")" }
    }
}
