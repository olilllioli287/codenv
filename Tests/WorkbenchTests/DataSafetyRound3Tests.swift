import AppKit
import Foundation
import XCTest
@testable import Workbench

/// 12/22 資料保存第 3 輪審查退件的回歸測試：每一條都先在修之前失敗過
final class DataSafetyRound3Tests: XCTestCase {
    private var logs: [String] = []
    private var oldPrepare = Handoff.prepareSandbox

    override func setUp() {
        super.setUp()
        logs = []
        oldPrepare = Handoff.prepareSandbox
        EventLog.testSink = { [weak self] _, message in DispatchQueue.main.async { self?.logs.append(message) } }
        Store.closed = []
    }

    override func tearDown() {
        EventLog.testSink = nil
        Handoff.unitTestCLI = nil
        Handoff.prepareSandbox = oldPrepare
        Store.closed = []
        super.tearDown()
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("data-safety3-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func script(_ url: URL, _ body: String) throws {
        try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    // MARK: - 1. 沙盒聊天室的交接摘要要在沙盒裡跑

    /// 假 nono 記下收到的參數，再執行 `--` 後面的東西；假 claude 留下「我有跑」與帶進來的權杖
    private func fakeTools(_ dir: URL) throws -> (nono: URL, claude: URL, nonoArgs: URL, claudeRan: URL) {
        let nono = dir.appendingPathComponent("nono"), claude = dir.appendingPathComponent("claude")
        let nonoArgs = dir.appendingPathComponent("nono-args"), claudeRan = dir.appendingPathComponent("claude-ran")
        try script(nono, "printf '%s\\n' \"$@\" > '\(nonoArgs.path)'\nwhile [ \"$1\" != \"--\" ]; do shift; done\nshift\nINSIDE_FAKE_NONO=1 exec \"$@\"")
        try script(claude, "printf '%s|%s|%s\\n' \"$INSIDE_FAKE_NONO\" \"$CLAUDE_CODE_OAUTH_TOKEN\" \"$1\" > '\(claudeRan.path)'\necho '{\"result\":\"交接內容\",\"is_error\":false}'")
        return (nono, claude, nonoArgs, claudeRan)
    }

    private func writeHandoff(_ dir: URL, sandbox: Bool) -> Result<String, HandoffError>? {
        let done = expectation(description: "交接寫完")
        var result: Result<String, HandoffError>?
        Handoff.write(session: UUID(), directory: dir.path, model: nil, effort: nil, sandbox: sandbox) { result = $0; done.fulfill() }
        wait(for: [done], timeout: 30)
        return result
    }

    func testSandboxedHandoffSummaryRunsInsideSandbox() throws {
        let dir = try makeTempDir("handoff-sandbox")
        let fake = try fakeTools(dir)
        Handoff.unitTestCLI = fake.claude.path
        var preparedFor: [String] = []
        Handoff.prepareSandbox = { path in
            preparedFor.append(path)
            return .success(.init(prefix: [fake.nono.path, "run", "-s", "--profile", "/p.json", "--allow-cwd", "--"],
                                  env: ["CLAUDE_CODE_OAUTH_TOKEN": "sandbox-token"], longLived: true))
        }
        guard case .success(let text)? = writeHandoff(dir, sandbox: true) else { return XCTFail("交接沒寫成") }
        XCTAssertEqual(text, "交接內容")
        XCTAssertEqual(preparedFor, [dir.path], "沙盒只開放這間的工作資料夾")
        let args = (try? String(contentsOf: fake.nonoArgs, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        XCTAssertEqual(Array(args.prefix(8)), ["run", "-s", "--profile", "/p.json", "--allow-cwd", "--", fake.claude.path, "-p"], "實際啟動的是 nono，claude 接在後面")
        XCTAssertEqual(try String(contentsOf: fake.claudeRan, encoding: .utf8), "1|sandbox-token|-p\n")
    }

    func testHandoffNeverFallsBackToUnsandboxedRun() throws {
        let dir = try makeTempDir("handoff-sandbox-fail")
        let fake = try fakeTools(dir)
        Handoff.unitTestCLI = fake.claude.path
        Handoff.prepareSandbox = { _ in .failure(.text("找不到 nono")) }
        guard case .failure(let why)? = writeHandoff(dir, sandbox: true) else { return XCTFail("沙盒帶不進去時不可以產生摘要") }
        XCTAssertTrue(why.message.contains("找不到 nono"), why.message)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fake.claudeRan.path), "claude 不可以在沙盒外執行")
    }

    func testOrdinaryHandoffDoesNotUseSandbox() throws {
        let dir = try makeTempDir("handoff-plain")
        let fake = try fakeTools(dir)
        Handoff.unitTestCLI = fake.claude.path
        Handoff.prepareSandbox = { _ in XCTFail("一般聊天室不必準備沙盒"); return .failure(.text("")) }
        guard case .success? = writeHandoff(dir, sandbox: false) else { return XCTFail("交接沒寫成") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fake.nonoArgs.path))
    }

    // MARK: - 2. 元素壞掉的看板不能蓋掉好備份

    private func board(_ goals: [Any], items: [Any] = []) -> [String: Any] { ["items": items, "goals": goals] }
    private func goal(_ i: Int) -> [String: Any] {
        ["id": "g\(i)", "title": "目標 \(i)", "status": "active", "steps": [["id": "s\(i)", "text": "步驟", "state": "todo"]]]
    }

    func testBoardWithBrokenElementsNeverReplacesGoodBackup() {
        let good = board([goal(1)])
        for (name, broken) in [("空值", board([NSNull(), NSNull(), NSNull()])), ("缺標題", board([["id": "g1", "status": "active", "steps": []] as [String: Any], goal(2)])),
                               ("步驟壞掉", board([["id": "g1", "title": "目標", "status": "active", "steps": [["id": "s"], ["id": "t"]]] as [String: Any], ["x": 1]])),
                               ("項目不是物件", board([goal(1)], items: ["字串", 3]))] as [(String, [String: Any])] {
            XCTAssertFalse(CollabBoardModel.shouldRotateBackup(current: broken, backup: good), name)
        }
        XCTAssertTrue(CollabBoardModel.shouldRotateBackup(current: board([goal(1), goal(2)]), backup: good))
        XCTAssertTrue(CollabBoardModel.shouldRotateBackup(current: good, backup: board([NSNull(), NSNull(), NSNull()])), "備份才是壞的那份：好的看板要換得上去")
        XCTAssertTrue(CollabBoardModel.shouldRotateBackup(current: board([NSNull(), goal(1), goal(2)]), backup: board([NSNull(), goal(1)])), "兩邊壞的一樣多，照元素數")
    }

    /// 走真的寫入路徑：App 內改看板、回報問題，都不能把好備份換成壞的，並留紀錄
    func testBrokenBoardKeepsBackupThroughRealWrites() throws {
        let goodBytes = try JSONSerialization.data(withJSONObject: board([goal(1)]))
        let badBytes = try JSONSerialization.data(withJSONObject: board([NSNull(), NSNull(), NSNull()]))
        func prepare(_ name: String) throws -> URL {
            let collab = try makeTempDir(name).appendingPathComponent("collab.json")
            try badBytes.write(to: collab)
            try goodBytes.write(to: collab.appendingPathExtension("bak"))
            return collab
        }
        let first = try prepare("board-ask")
        XCTAssertNotNil(CollabBoardModel.addUnattendedDecisionProposal(title: "要不要", reason: "測試", by: "總指揮", collabFile: first))
        XCTAssertEqual(try Data(contentsOf: first.appendingPathExtension("bak")), goodBytes)
        let second = try prepare("board-report")
        _ = try BugReportStore.appendReport(description: "測試", chatTitle: nil, conversationID: nil, logOutcome: .empty, collabFile: second).get()
        XCTAssertEqual(try Data(contentsOf: second.appendingPathExtension("bak")), goodBytes)
        // 備份暫時讀不到（權限）：不知道裡面有多少，也不能蓋
        let third = try prepare("board-report-locked"), bak = third.appendingPathExtension("bak")
        try goodBytes.write(to: third)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: bak.path)
        _ = try BugReportStore.appendReport(description: "測試", chatTitle: nil, conversationID: nil, logOutcome: .empty, collabFile: third).get()
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: bak.path)[.posixPermissions] as? NSNumber)?.intValue, 0, "還是原來那一份")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(logs.filter { $0.contains("備份") && $0.contains("壞掉") }.count, 2, "保住備份要留紀錄：\(logs)")
    }

    /// codenv-todo 的 _board_health 用同一份案例測（scripts/test-todo-data-safety.py），兩邊要一致
    func testBoardHealthMatchesCommandLineTool() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/board-health-cases.json")
        let cases = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        XCTAssertGreaterThan(cases.count, 5)
        for item in cases {
            let health = CollabBoardModel.boardHealth(try XCTUnwrap(item["board"] as? [String: Any])), name = item["name"] as? String ?? "?"
            XCTAssertEqual(health.valid, item["valid"] as? Int, name)
            XCTAssertEqual(health.bad.count, item["bad"] as? Int, name)
        }
    }

    private func keptCopies(_ collab: URL) throws -> [Data] {
        try FileManager.default.contentsOfDirectory(at: collab.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("collab.json.bak-complete-") }.map { try Data(contentsOf: $0) }
    }

    /// App 端三條寫入路
    private let boardWriters = [
        ("ask", { (f: URL) in XCTAssertNotNil(CollabBoardModel.addUnattendedDecisionProposal(title: "要不要", reason: "測試", by: "總指揮", collabFile: f)) }),
        ("report", { (f: URL) in _ = try BugReportStore.appendReport(description: "測試", chatTitle: nil, conversationID: nil, logOutcome: .empty, collabFile: f).get() }),
        ("edit", { (f: URL) in
            let model = CollabBoardModel()
            model.collabFileOverride = f
            model.refreshAfterEdit = false
            model.setAutoReview(true)
            model.drainQueueForTest()
        })
    ] as [(String, (URL) throws -> Void)]

    /// 備份有完整的 A；主檔的 A 壞了，但多了兩個新目標。.bak 照常往前，完整的 A 要另外留一份
    func testCompleteBackupSurvivesWhenBrokenBoardHasMoreElements() throws {
        let complete = try JSONSerialization.data(withJSONObject: board([goal(1)]))
        let brokenA: [String: Any] = ["id": "g1", "status": "active", "steps": [["id": "s1", "text": "步驟", "state": "todo"]]]
        let current = try JSONSerialization.data(withJSONObject: board([brokenA, goal(2), goal(3)]))
        for (name, write) in boardWriters {
            let collab = try makeTempDir("board-keep-\(name)").appendingPathComponent("collab.json"), bak = collab.appendingPathExtension("bak")
            try current.write(to: collab)
            try complete.write(to: bak)
            try write(collab)
            XCTAssertEqual(try keptCopies(collab), [complete], "\(name)：完整的那份不能消失")
            XCTAssertEqual(try Data(contentsOf: bak), current, "\(name)：備份照常往前，不能停在舊版")
            // 之後再寫：同一筆壞的已經在備份裡，不再多留
            try write(collab)
            XCTAssertEqual(try keptCopies(collab).count, 1, name)
            // 過一陣子換另一個目標壞掉：那時的好備份也要留
            try write(collab)
            let secondGood = try Data(contentsOf: bak)
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: collab)) as? [String: Any])
            var goals = try XCTUnwrap(object["goals"] as? [Any])
            goals[0] = goal(1)              // A 修好了，換 B 壞：壞的數量一樣
            goals[1] = ["id": "g2", "status": "active", "steps": []] as [String: Any]
            object["goals"] = goals + [goal(8), goal(9)]
            try JSONSerialization.data(withJSONObject: object).write(to: collab)
            try write(collab)
            XCTAssertTrue(try keptCopies(collab).contains(secondGood), "\(name)：第二次出事時的備份也要留")
            XCTAssertEqual(try keptCopies(collab).count, 2, name)
        }
    }

    /// 目標 1 壞掉（缺標題），另外多兩個好的；note 讓壞掉的那筆內容可以一直變
    private func boardWithBrokenFirst(_ note: String) -> [String: Any] {
        board([["id": "g1", "status": "active", "note": note, "steps": [["id": "s1", "text": note, "state": "todo"]]] as [String: Any], goal(2), goal(3)])
    }

    /// 名字像副本、其實是指回 .bak 的連結（或資料夾）：不能當成已經有副本，不然 .bak 一換它就跟著變壞版
    func testLinkToBackupIsNotMistakenForKeptCopy() throws {
        let complete = try JSONSerialization.data(withJSONObject: board([goal(1)]))
        for (name, write) in boardWriters {
            let dir = try makeTempDir("board-fake-copy-\(name)"), collab = dir.appendingPathComponent("collab.json"), bak = collab.appendingPathExtension("bak")
            try JSONSerialization.data(withJSONObject: boardWithBrokenFirst("一")).write(to: collab)
            try complete.write(to: bak)
            let fake = dir.appendingPathComponent("collab.json.bak-complete-link"), folder = dir.appendingPathComponent("collab.json.bak-complete-folder")
            try FileManager.default.createSymbolicLink(at: fake, withDestinationURL: bak)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try write(collab)
            let real = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("collab.json.bak-complete-") && ![fake, folder].map(\.lastPathComponent).contains($0.lastPathComponent) }
            XCTAssertEqual(try real.map { try Data(contentsOf: $0) }, [complete], "\(name)：要真的另存一份")
        }
    }

    /// .bak 指到資料夾外面：不能跟過去讀，更不能把外面的內容複製進來
    func testBackupLinkedOutsideIsNeverReadOrCopied() throws {
        for (name, write) in boardWriters {
            let dir = try makeTempDir("board-outside-\(name)"), outside = try makeTempDir("board-secret").appendingPathComponent("other.json")
            var secret = goal(1)
            secret["title"] = "外部內容不可外流"
            let secretBytes = try JSONSerialization.data(withJSONObject: board([secret]))
            try secretBytes.write(to: outside)
            let collab = dir.appendingPathComponent("collab.json"), bak = collab.appendingPathExtension("bak")
            try JSONSerialization.data(withJSONObject: boardWithBrokenFirst("一")).write(to: collab)
            try FileManager.default.createSymbolicLink(at: bak, withDestinationURL: outside)
            try write(collab)
            for file in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey])
            where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("外部內容不可外流"), "\(name)：\(file.lastPathComponent)")
            }
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: bak.path), outside.path, "\(name)：連結留著不動")
            XCTAssertEqual(try Data(contentsOf: outside), secretBytes, name)
            XCTAssertTrue(String(decoding: try Data(contentsOf: collab), as: UTF8.self).count > 0)
        }
    }

    /// 同一筆壞的內容一直變：還是那一筆，不能每改一次就多留一份
    func testChangingBrokenElementKeepsOnlyOneCopy() throws {
        let complete = try JSONSerialization.data(withJSONObject: board([goal(1)]))
        for (name, write) in boardWriters {
            let collab = try makeTempDir("board-changing-\(name)").appendingPathComponent("collab.json")
            try JSONSerialization.data(withJSONObject: boardWithBrokenFirst("一")).write(to: collab)
            try complete.write(to: collab.appendingPathExtension("bak"))
            try write(collab)
            for note in ["二", "三", "四"] {
                var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: collab)) as? [String: Any])
                var goals = try XCTUnwrap(object["goals"] as? [Any])
                goals[0] = try XCTUnwrap(boardWithBrokenFirst(note)["goals"] as? [Any])[0]
                object["goals"] = goals
                let changed = try JSONSerialization.data(withJSONObject: object)
                try changed.write(to: collab)
                try write(collab)
                XCTAssertEqual(try Data(contentsOf: collab.appendingPathExtension("bak")), changed, "\(name)：備份照常往前")
            }
            XCTAssertEqual(try keptCopies(collab), [complete], "\(name)：只留最早完整的那份")
        }
    }

    /// 留不下來就不換 .bak
    func testBackupIsNotReplacedWhenCompleteCopyCannotBeKept() throws {
        let dir = try makeTempDir("board-keep-fail"), collab = dir.appendingPathComponent("collab.json")
        let complete = try JSONSerialization.data(withJSONObject: board([goal(1)]))
        try complete.write(to: collab.appendingPathExtension("bak"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        XCTAssertFalse(CollabBoardModel.prepareBackupRotation(current: board([NSNull(), goal(2), goal(3)]), for: collab))
        XCTAssertTrue(CollabBoardModel.prepareBackupRotation(current: board([goal(2), goal(3)]), for: collab), "沒有壞元素就不必留")
    }

    // MARK: - 移除專案：只移走視窗上看到的那幾間

    func testRemoveProjectAsksAgainWhenChatsWereAddedMeanwhile() throws {
        for existing in [0, 1] {
            let dir = try makeTempDir("project-changed")
            let store = Store(directory: dir)
            let project = store.addProject(path: dir.appendingPathComponent("專案").path)
            for _ in 0..<existing { _ = store.createConversation(in: project.id) }
            let prompt = try XCTUnwrap(store.projectRemovalPrompt(project.id, busy: 0))
            let late = store.createConversation(in: project.id)
            var closed: [UUID] = []
            XCTAssertThrowsError(try store.removeProjectKeepingBackup(project.id, confirmed: prompt.chats) { closed.append($0) }) { XCTAssertTrue($0 is ProjectRemovalChanged, "\($0)") }
            XCTAssertEqual(closed, [], "原本 \(existing) 間：不能先關掉")
            XCTAssertNotNil(store.conversation(late.id))
            XCTAssertEqual(store.conversations(in: project.id).count, existing + 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(Store.projectBackupFolder).path), "什麼都沒做就不留備份")
            // 重新問過、看到新的清單之後照常移除
            let again = try XCTUnwrap(store.projectRemovalPrompt(project.id, busy: 0))
            XCTAssertEqual(again.total, existing + 1)
            XCTAssertNotNil(try store.removeProjectKeepingBackup(project.id, confirmed: again.chats) { closed.append($0) })
            XCTAssertNil(store.project(project.id))
        }
    }

    func testRemoveProjectGoesOnWhenChatsWereRemovedMeanwhile() throws {
        let dir = try makeTempDir("project-fewer")
        let store = Store(directory: dir)
        let project = store.addProject(path: dir.appendingPathComponent("專案").path)
        let gone = store.createConversation(in: project.id)
        _ = store.createConversation(in: project.id)
        let prompt = try XCTUnwrap(store.projectRemovalPrompt(project.id, busy: 0))
        store.removeConversation(gone.id)
        XCTAssertNotNil(try store.removeProjectKeepingBackup(project.id, confirmed: prompt.chats) { _ in })
    }

    // MARK: - 3. 單字區保護時不能交接

    /// 單字區設定檔有一段壞掉、副本又存不成：進保護，但讀得懂的聊天室照樣開著
    private func protectedVocabStore() throws -> (store: Store, chat: Conversation, dir: URL, vocab: URL, bytes: Data) {
        let dir = try makeTempDir("vocab-protected")
        let store = Store(directory: dir)
        let folder = dir.appendingPathComponent("vocab")
        let good = try XCTUnwrap(store.createVocabConversation(directory: folder, title: "單字一"))
        let broken = try XCTUnwrap(store.createVocabConversation(directory: folder, title: "單字二"))
        XCTAssertTrue(store.saveNow())
        let url = dir.appendingPathComponent("vocab-state.json")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var chats = try XCTUnwrap(object["conversations"] as? [[String: Any]])
        chats[try XCTUnwrap(chats.firstIndex { $0["id"] as? String == broken.id.uuidString })]["title"] = 123
        object["conversations"] = chats
        let bytes = try JSONSerialization.data(withJSONObject: object)
        try bytes.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        Store.closed = []
        let reopened = Store(directory: dir)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        XCTAssertTrue(reopened.isVocabSaveProtected, "測試前提")
        return (reopened, try XCTUnwrap(reopened.conversation(good.id)), dir, url, bytes)
    }

    func testProtectedVocabChatCannotStartHandoff() throws {
        let fx = try protectedVocabStore()
        let reason = try XCTUnwrap(fx.store.vocabHandoffBlockReason(for: fx.chat), "建立新聊天室之前就要擋下")
        XCTAssertTrue(reason.contains("單字區"), reason)
        let home = fx.store.createConversation(in: fx.store.addProject(path: fx.dir.appendingPathComponent("home").path).id)
        XCTAssertNil(fx.store.vocabHandoffBlockReason(for: home), "其他聊天室照常交接")
    }

    func testSaveReportsFailureWhenNewVocabChatCannotBeWritten() throws {
        let fx = try protectedVocabStore()
        XCTAssertTrue(fx.store.saveNow(), "單字區沒有新東西，首頁照常存")
        var asked = 0
        fx.store.onSaveProblem = { _ in asked += 1; return true }
        // 交接建立新聊天室的同一串動作
        let new = fx.store.createConversation(in: fx.chat.projectID)
        fx.store.inheritHandoffFields(from: fx.chat, to: new.id)
        XCTAssertTrue(fx.store.wantsVocab(try XCTUnwrap(fx.store.conversation(new.id))), "測試前提")
        XCTAssertFalse(fx.store.saveNow(), "新的單字聊天室哪個檔都沒寫，不能說存好了")
        XCTAssertFalse(fx.store.saveNow())
        XCTAssertEqual(asked, 1, "講一次就好")
        XCTAssertEqual(try Data(contentsOf: fx.vocab), fx.bytes, "受保護的原檔不能動")
        fx.store.removeConversation(new.id)
        XCTAssertTrue(fx.store.saveNow(), "拿掉之後恢復正常")
    }

    func testQuitListsProtectedVocabChanges() throws {
        let fx = try protectedVocabStore()
        XCTAssertEqual(fx.store.unsavedAfterRetry().vocab, [], "沒有改動就直接結束")
        XCTAssertNil(AppDelegate.quitWarning(store: fx.store, lostDrafts: [], arguments: ["codenv"]))
        fx.store.rename(fx.chat.id, to: "改過的名字", byUser: true)
        XCTAssertTrue(fx.store.saveNow(), "首頁的存檔不受影響")
        let unsaved = fx.store.unsavedAfterRetry(), lost = unsaved.vocab
        XCTAssertEqual(unsaved.state, [], "首頁已經存好")
        XCTAssertTrue(lost.contains { $0.contains("改過的名字") }, "\(lost)")
        XCTAssertFalse(lost.contains { $0.contains("視窗位置") }, "首頁已經存好，不要說版面會不見：\(lost)")
    }

    /// 不逐欄列舉：任何會存檔的設定改了，⌘ Q 都要列出來；只是打開看過不算
    func testQuitNoticesAnyProtectedVocabSetting() throws {
        let changes: [(String, (inout Conversation) -> Void)] = [
            ("沙盒", { $0.sandbox = true }), ("權限", { $0.permissionMode = "plan" }), ("MCP", { $0.mcp = "none" }), ("強度", { $0.effort = "high" }),
            ("帳號", { $0.claudeAccountID = UUID() }), ("順序", { $0.order = 99 }), ("worktree", { $0.worktreePath = "/tmp/x" })]
        for (name, change) in changes {
            let fx = try protectedVocabStore()
            let i = try XCTUnwrap(fx.store.conversations.firstIndex { $0.id == fx.chat.id })
            fx.store.conversations[i].lastOpened = Date()
            XCTAssertEqual(fx.store.unsavedAfterRetry().vocab, [], "只是打開看過，不必攔")
            change(&fx.store.conversations[i])
            XCTAssertTrue(fx.store.unsavedAfterRetry().vocab.contains { $0.contains("單字一") }, name)
        }
        // 分組與版面也在單字區的檔案裡
        let fx = try protectedVocabStore()
        let g = try XCTUnwrap(fx.store.groups.firstIndex { $0.id == fx.store.vocabGroupID })
        fx.store.groups[g].name = "改過的組名"
        XCTAssertFalse(fx.store.unsavedAfterRetry().vocab.isEmpty, "單字區的組改了也沒存")
    }

    /// 首頁存不進去時也一樣比整份；沒動過的不要列
    func testQuitNoticesAnyHomeSettingWhenStateCannotBeSaved() throws {
        let dir = try makeTempDir("quit-any")
        let store = Store(directory: dir)
        let p = store.addProject(path: dir.path)
        let changed = store.createConversation(in: p.id), same = store.createConversation(in: p.id)
        store.rename(changed.id, to: "改了沙盒", byUser: true)
        store.rename(same.id, to: "沒動過", byUser: true)
        XCTAssertTrue(store.saveNow())
        let i = try XCTUnwrap(store.conversations.firstIndex { $0.id == changed.id })
        store.conversations[i].sandbox = true
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        let lost = store.unsavedAfterRetry().state
        XCTAssertTrue(lost.contains { $0.contains("改了沙盒") }, "\(lost)")
        XCTAssertFalse(lost.contains { $0.contains("沒動過") }, "\(lost)")
    }

    func testQuitWarningExplainsVocabProtectionInsteadOfDiskSpace() throws {
        let fx = try protectedVocabStore()
        fx.store.rename(fx.chat.id, to: "改過的名字", byUser: true)
        let text = try XCTUnwrap(AppDelegate.quitWarning(store: fx.store, lostDrafts: [], arguments: ["codenv"]))
        XCTAssertTrue(text.contains("損壞") && text.contains("受保護") && text.contains("改過的名字"), text)
        XCTAssertFalse(text.contains("磁碟"), "清空間也存不進去，不能叫人去清：\(text)")
        // 同時有草稿寫不進去：兩件事都要講
        let both = try XCTUnwrap(AppDelegate.quitWarning(store: fx.store, lostDrafts: ["有草稿的那間"], arguments: ["codenv"]))
        for expected in ["受保護", "改過的名字", "磁碟", "有草稿的那間"] { XCTAssertTrue(both.contains(expected), "\(expected)：\(both)") }
    }

    // MARK: - 5. 逾時只收掉自己那張視窗

    func testQuitWarningWaitsUntilItsOwnWindowIsOnTop() {
        var tries = 0, aborted = false
        let started = Date()
        let answer = AppDelegate.modalResponse(timeout: 0.2, retry: 0.1, abort: {
            tries += 1
            if tries >= 3 { aborted = true }
            return aborted
        }) {
            while !aborted, Date().timeIntervalSince(started) < 3 { RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.05)) }
            return aborted ? .abort : .alertSecondButtonReturn
        }
        XCTAssertEqual(answer, .abort)
        XCTAssertEqual(tries, 3, "被別張視窗蓋住就稍後再試，收掉之後不再試")
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(tries, 3)
        XCTAssertEqual(logs.filter { $0.contains("沒有回應") }.count, 1, "真的收掉才記一次：\(logs)")
    }

    /// 目標視窗不是目前的 modal（這裡根本沒有 modal）：不能送出 stopModal，否則會停掉別張
    @MainActor
    func testStopModalOnlyTouchesItsOwnWindow() {
        _ = NSApplication.shared
        let mine = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        mine.isReleasedWhenClosed = false
        XCTAssertFalse(AppDelegate.stopModalFromTimer(mine))
        XCTAssertFalse(AppDelegate.stopModalFromTimer(mine, current: NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)))
    }

    // MARK: - 6. 大草稿：檔案換好就算成功，全部合計最多 2 秒，主執行緒不等背景的鎖

    @MainActor
    private func makePane(_ dir: URL, _ text: String) -> ChatPane {
        _ = NSApplication.shared
        let theme = Theme(font: .monospacedSystemFont(ofSize: 14, weight: .regular), boldFont: .monospacedSystemFont(ofSize: 14, weight: .bold),
                          lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark)
        let pane = ChatPane(session: ChatSession(claudeSession: UUID(), directory: dir.path), theme: theme)
        pane.conversationID = UUID()
        pane.configureDraftPersistence(directory: dir)
        pane.inputBar.textView.string = text
        return pane
    }

    /// 刪不掉要老實回 false；但沒有東西會遺失的時候不能擋住結束或交接
    @MainActor
    func testDraftDeletionFailureIsReportedWithoutBlockingQuit() throws {
        let dir = try makeTempDir("draft-delete"), drafts = dir.appendingPathComponent("drafts")
        let pane = makePane(dir, "舊草稿")
        XCTAssertTrue(pane.flushDraft())
        pane.inputBar.textView.string = ""
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: drafts.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: drafts.path) }
        XCTAssertFalse(try XCTUnwrap(pane.draftPersistence).remove(), "檔案還在就不能說刪好了")
        XCTAssertFalse(pane.flushDraft())
        XCTAssertEqual(DraftPersistence(directory: dir, conversationID: try XCTUnwrap(pane.conversationID)).read()?.text, "舊草稿", "測試前提：真的還在")
        XCTAssertEqual(AppDelegate.unsavedDrafts([(title: "甲", pane: pane)]), [], "輸入框是空的，沒有東西會不見，不擋結束")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: drafts.path)
        XCTAssertTrue(pane.flushDraft())
        XCTAssertTrue(try XCTUnwrap(pane.draftPersistence).remove(), "本來就沒有檔案也算刪好")
    }

    /// 交接搬草稿：新的那份已經存好、舊輸入框也清空了，只差舊檔刪不掉，不能回報搬移失敗
    @MainActor
    func testMoveDraftSucceedsWhenOldFileCannotBeDeleted() throws {
        let oldDir = try makeTempDir("draft-move-old"), newDir = try makeTempDir("draft-move-new")
        let source = makePane(oldDir, Self.large), target = makePane(newDir, "")
        let file = try XCTUnwrap(source.draftPersistence).fileURL
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path) }
        // 兩邊都寫好之後、清掉來源之前，把來源的檔案鎖住
        try XCTUnwrap(target.draftPersistence).testAfterPrimaryCommitBeforeImageCleanup = {
            try? FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file.path)
        }
        XCTAssertTrue(source.moveDraft(to: target))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "測試前提：真的刪不掉")
        XCTAssertEqual(target.inputBar.textView.string, Self.large)
        XCTAssertEqual(source.inputBar.textView.string, "")
    }

    private static let large = String(repeating: "草稿", count: 200_000)

    @MainActor
    func testQuitWaitsAtMostTwoSecondsForAllLargeDraftsTogether() throws {
        let dir = try makeTempDir("quit-many")
        let panes = ["甲", "乙", "丙"].map { ($0, makePane(dir, Self.large)) }
        let gate = DispatchSemaphore(value: 0)
        for (_, pane) in panes { try XCTUnwrap(pane.draftPersistence).largeWriteState.queue.async { _ = gate.wait(timeout: .now() + 20) } }
        let started = Date()
        XCTAssertEqual(AppDelegate.unsavedDrafts(panes.map { (title: $0.0, pane: $0.1) }), ["甲", "乙", "丙"])
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "合計 2 秒，不是每間 2 秒")
        for _ in panes { gate.signal() }
        for (_, pane) in panes { XCTAssertEqual(pane.draftPersistence?.waitForWritesForTest(), true) }
    }

    @MainActor
    func testSlowImageCleanupStillCountsAsSaved() throws {
        let dir = try makeTempDir("quit-cleanup")
        let pane = makePane(dir, Self.large)
        let persistence = try XCTUnwrap(pane.draftPersistence)
        let gate = DispatchSemaphore(value: 0)
        persistence.testAfterPrimaryCommitBeforeImageCleanup = { _ = gate.wait(timeout: .now() + 20) }
        XCTAssertEqual(AppDelegate.unsavedDrafts([(title: "甲", pane: pane)]), [], "檔案已經換好就是存好了")
        XCTAssertEqual(DraftPersistence(directory: dir, conversationID: try XCTUnwrap(pane.conversationID)).read()?.text, Self.large)
        XCTAssertFalse(persistence.hasPendingLargeWrite)
        gate.signal()
        XCTAssertTrue(persistence.waitForWritesForTest())
    }

    @MainActor
    func testQuitDoesNotWaitForeverForBackgroundLock() throws {
        for text in [Self.large, "短草稿", ""] {
            let dir = try makeTempDir("quit-lock")
            let pane = makePane(dir, text)
            let state = try XCTUnwrap(pane.draftPersistence).largeWriteState
            let held = DispatchSemaphore(value: 0), released = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                state.withInvalidatedLock { held.signal(); Thread.sleep(forTimeInterval: 4) }
                released.signal()
            }
            held.wait()
            let started = Date()
            let lost = AppDelegate.unsavedDrafts([(title: "甲", pane: pane)])
            XCTAssertLessThan(Date().timeIntervalSince(started), 3, "\(text.count) 字")
            XCTAssertEqual(lost, text.isEmpty ? [] : ["甲"])
            released.wait()
            XCTAssertEqual(AppDelegate.unsavedDrafts([(title: "甲", pane: pane)]), [], "鎖放開之後照常存得進去")
        }
    }
}
