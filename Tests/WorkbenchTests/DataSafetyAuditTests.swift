import Darwin
import Foundation
import XCTest
@testable import Workbench

/// 12/22 資料保存審查（audit/2026-12-22/burn/audit/1-資料保存.md）的回歸測試：每一條都先在修之前失敗過
final class DataSafetyAuditTests: XCTestCase {
    private var logs: [String] = []

    override func setUp() {
        super.setUp()
        logs = []
        EventLog.testSink = { [weak self] _, message in self?.logs.append(message) }
        Store.closed = []
    }

    override func tearDown() {
        EventLog.testSink = nil
        Store.closed = []
        super.tearDown()
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("data-safety-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    /// /var 與 /private/var 是同一個地方，要先統一寫法再比。resolvingSymlinksInPath 對還沒建立的路徑不會統一，所以直接去掉 /private
    private func isInside(_ url: URL, _ root: URL) -> Bool {
        func plain(_ u: URL) -> String {
            let path = u.standardizedFileURL.resolvingSymlinksInPath().path
            return path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
        }
        return plain(url).hasPrefix(plain(root) + "/")
    }

    private func setMode(_ mode: Int, _ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    // MARK: - 1. 移除專案

    private func makeProjectStore() throws -> (store: Store, dir: URL, project: Project, chats: [Conversation]) {
        let dir = try makeTempDir("project")
        let store = Store(directory: dir)
        let project = store.addProject(path: dir.appendingPathComponent("程式作業").path)
        let a = store.createConversation(in: project.id), b = store.createConversation(in: project.id)
        store.rename(a.id, to: "期末專題", byUser: true)
        store.setTopic(a.id, "負責期末專題", byUser: true)
        store.rename(b.id, to: "舊作業", byUser: true)
        let i = try XCTUnwrap(store.conversations.firstIndex { $0.id == b.id })
        store.conversations[i].archiveReadmeAt = Date()      // 不觸發封存摘要
        store.setArchived(b.id, true)
        return (store, dir, project, [a, b])
    }

    func testRemoveProjectPromptSaysHowManyChatsWillGo() throws {
        let fx = try makeProjectStore()
        let prompt = try XCTUnwrap(fx.store.projectRemovalPrompt(fx.project.id, busy: 0))
        XCTAssertEqual(prompt.total, 2)
        XCTAssertEqual(prompt.archived, 1)
        XCTAssertTrue(prompt.info.contains("2 間聊天室"), prompt.info)
        XCTAssertTrue(prompt.info.contains("1 間已封存"), prompt.info)
    }

    func testRemoveProjectLeavesRestorableBackupAndLogsWhere() throws {
        let fx = try makeProjectStore()
        try Data("[]".utf8).write(to: fx.dir.appendingPathComponent("schedules.json"))
        var closed: [UUID] = []
        let backup = try XCTUnwrap(try fx.store.removeProjectKeepingBackup(fx.project.id, confirmed: Set(fx.chats.map(\.id))) { closed.append($0) }, "有聊天室的專案移除前要留一份副本")
        XCTAssertEqual(Set(closed), Set(fx.chats.map(\.id)))
        XCTAssertTrue(fx.store.conversations(in: fx.project.id).isEmpty)
        XCTAssertNil(fx.store.project(fx.project.id))
        XCTAssertTrue(logs.contains { $0.contains(backup.path) }, "事件紀錄要寫出副本位置：\(logs)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.appendingPathComponent("schedules.json").path), "移除聊天室會連帶清排程，副本要含排程檔")

        // 照副本開起來，名稱、說明、封存狀態都在
        let restored = Store(directory: backup)
        XCTAssertFalse(restored.loadFailed)
        XCTAssertEqual(restored.project(fx.project.id)?.path, fx.project.path)
        XCTAssertEqual(restored.conversation(fx.chats[0].id)?.title, "期末專題")
        XCTAssertEqual(restored.conversation(fx.chats[0].id)?.topic, "負責期末專題")
        XCTAssertEqual(restored.conversation(fx.chats[1].id)?.manualArchive, true)
    }

    func testRemoveProjectStopsWhenBackupCannotBeWritten() throws {
        let fx = try makeProjectStore()
        XCTAssertTrue(fx.store.saveNow())
        try setMode(0o555, fx.dir)
        var closed = 0
        XCTAssertThrowsError(try fx.store.removeProjectKeepingBackup(fx.project.id, confirmed: Set(fx.chats.map(\.id))) { _ in closed += 1 })
        XCTAssertEqual(closed, 0, "備份失敗就不能先把聊天室關掉")
        XCTAssertEqual(fx.store.conversations(in: fx.project.id).count, 2)
        XCTAssertNotNil(fx.store.project(fx.project.id))
    }

    func testRemoveEmptyProjectStaysSimple() throws {
        let dir = try makeTempDir("empty-project")
        let store = Store(directory: dir)
        let p = store.addProject(path: dir.appendingPathComponent("空的").path)
        XCTAssertEqual(store.projectRemovalPrompt(p.id, busy: 0)?.total, 0)
        XCTAssertNil(try store.removeProjectKeepingBackup(p.id, confirmed: []) { _ in })
        XCTAssertNil(store.project(p.id))
    }

    // MARK: - 2. ⌘ Q 與存檔失敗

    func testQuitWarnsAndListsWhatWillBeLostWhenStateCannotBeSaved() throws {
        let dir = try makeTempDir("quit")
        let store = Store(directory: dir)
        let p = store.addProject(path: dir.path)
        let old = store.createConversation(in: p.id)
        store.rename(old.id, to: "原本的名字", byUser: true)
        XCTAssertTrue(store.saveNow())

        try setMode(0o555, dir)
        store.rename(old.id, to: "改過的名字", byUser: true)
        let new = store.createConversation(in: p.id)
        store.rename(new.id, to: "磁碟滿時開的", byUser: true)
        XCTAssertFalse(store.saveNow())

        let text = try XCTUnwrap(AppDelegate.quitWarning(store: store, lostDrafts: ["有草稿的那間"], arguments: ["codenv"]))
        for expected in ["磁碟滿時開的", "改過的名字", "有草稿的那間"] { XCTAssertTrue(text.contains(expected), "\(expected)：\(text)") }
        // 測試實例不跳
        XCTAssertNil(AppDelegate.quitWarning(store: store, lostDrafts: [], arguments: ["codenv", "--background"]))
        XCTAssertNil(AppDelegate.quitWarning(store: store, lostDrafts: [], arguments: ["codenv", "--state-dir", dir.path]))

        // 空間恢復：結束前那一次補存成功就不問，而且真的存進去了
        try setMode(0o755, dir)
        XCTAssertNil(AppDelegate.quitWarning(store: store, lostDrafts: [], arguments: ["codenv"]))
        XCTAssertEqual(Store(directory: dir).conversation(new.id)?.title, "磁碟滿時開的")
    }

    func testQuitCheckShowsOnlyOneWarning() throws {
        let dir = try makeTempDir("quit-once")
        let store = Store(directory: dir)
        XCTAssertTrue(store.saveNow())
        var sheets = 0
        store.onSaveProblem = { _ in sheets += 1; return true }
        try setMode(0o555, dir)
        XCTAssertNotNil(AppDelegate.quitWarning(store: store, lostDrafts: [], arguments: ["codenv"]))
        XCTAssertEqual(sheets, 0, "結束前的檢查自己會跳視窗，不能再疊一張「設定還沒存好」")
        XCTAssertFalse(store.saveNow())
        XCTAssertEqual(sheets, 0, "剛剛才在結束視窗講過，取消後不必馬上再講一次")
    }

    func testProtectedModeAndLostDraftsShareOneQuitWarning() throws {
        let dir = try makeTempDir("quit-protected")
        try Data("{壞掉".utf8).write(to: dir.appendingPathComponent("state.json"))
        let store = Store(directory: dir)
        XCTAssertTrue(store.isSaveProtected)
        let text = try XCTUnwrap(AppDelegate.quitWarning(store: store, lostDrafts: ["有草稿的那間"], arguments: ["codenv"]))
        XCTAssertTrue(text.contains("state.json") && text.contains("有草稿的那間"), text)
    }

    func testProtectedModeWarningIsRetriedWhenBlocked() throws {
        let dir = try makeTempDir("protected-notice")
        try Data("{壞掉".utf8).write(to: dir.appendingPathComponent("state.json"))
        let store = Store(directory: dir)
        var asked = 0, sheetOpen = true
        store.onSaveProblem = { _ in asked += 1; return !sheetOpen }
        XCTAssertFalse(store.saveNow())
        sheetOpen = false
        XCTAssertFalse(store.saveNow())
        XCTAssertFalse(store.saveNow())
        XCTAssertEqual(asked, 2, "被擋住就下次補跳；跳過之後 10 分鐘內不重複")
    }

    /// 登出、關機也會走結束流程：沒人按時要自己收掉，不能一直卡著
    func testQuitWarningGivesUpAfterTimeout() {
        var aborted = false
        let started = Date()
        let answer = AppDelegate.modalResponse(timeout: 0.2, abort: { aborted = true; return true }) {
            while !aborted, Date().timeIntervalSince(started) < 3 { RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.05)) }
            return aborted ? .abort : .alertSecondButtonReturn
        }
        XCTAssertTrue(aborted)
        XCTAssertEqual(answer, .abort)
        XCTAssertTrue(logs.contains { $0.contains("沒有回應") }, "逾時要留紀錄：\(logs)")
        // 有人回答就不會再觸發
        aborted = false
        XCTAssertEqual(AppDelegate.modalResponse(timeout: 0.1, abort: { aborted = true; return true }) { .alertSecondButtonReturn }, .alertSecondButtonReturn)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertFalse(aborted)
    }

    /// 1 MB 以上的草稿平常走背景寫入：結束前要等它寫完再判斷，不能每次都誤報「存不進去」
    @MainActor
    func testLargeDraftIsSavedBeforeQuitWithoutFalseWarning() throws {
        let dir = try makeTempDir("quit-large-draft")
        _ = NSApplication.shared
        let theme = Theme(font: .monospacedSystemFont(ofSize: 14, weight: .regular), boldFont: .monospacedSystemFont(ofSize: 14, weight: .bold),
                          lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark)
        let pane = ChatPane(session: ChatSession(claudeSession: UUID(), directory: dir.path), theme: theme)
        let id = UUID()
        pane.conversationID = id
        pane.configureDraftPersistence(directory: dir)
        let text = String(repeating: "草稿", count: 200_000)
        XCTAssertTrue(DraftPersistence.requiresBackground(text: text))
        pane.inputBar.textView.string = text
        XCTAssertTrue(pane.beginDraftSaveBeforeQuit(deadline: Date().addingTimeInterval(2))())
        XCTAssertEqual(DraftPersistence(directory: dir, conversationID: id).read()?.text, text)

        let drafts = dir.appendingPathComponent("drafts")
        try setMode(0o555, drafts)
        defer { try? setMode(0o755, drafts) }
        pane.inputBar.textView.string = text + "又改了"
        XCTAssertFalse(pane.beginDraftSaveBeforeQuit(deadline: Date().addingTimeInterval(2))(), "真的寫不進去才算沒存好")
    }

    func testSaveProblemIsShownLaterWhenFirstNoticeWasBlocked() throws {
        let dir = try makeTempDir("notice")
        let store = Store(directory: dir)
        XCTAssertTrue(store.saveNow())
        var asked = 0, sheetOpen = true
        store.onSaveProblem = { _ in asked += 1; return !sheetOpen }
        try setMode(0o555, dir)
        XCTAssertFalse(store.saveNow())
        sheetOpen = false
        XCTAssertFalse(store.saveNow())
        XCTAssertEqual(asked, 2, "第一次被別的視窗擋住，下一次失敗要補跳")
        XCTAssertFalse(store.saveNow())
        XCTAssertEqual(asked, 2, "跳過一次就不再重複")
    }

    func testChatMovedIntoVocabIsNeverMissingFromBothFiles() throws {
        let dir = try makeTempDir("vocab-move")
        let store = Store(directory: dir)
        let p = store.addProject(path: dir.path)
        let chat = store.createConversation(in: p.id)
        store.rename(chat.id, to: "要搬進單字區的", byUser: true)
        XCTAssertNotNil(store.createVocabConversation(directory: dir.appendingPathComponent("vocab"), title: "單字一"))
        XCTAssertTrue(store.saveNow())
        store.move(chat.id, toGroup: try XCTUnwrap(store.vocabGroupID))
        XCTAssertTrue(store.wantsVocab(try XCTUnwrap(store.conversation(chat.id))), "測試前提：已搬進單字區")

        // vocab-state.json 的暫存檔寫不進去（那個名字被資料夾占住）
        let blocker = dir.appendingPathComponent("vocab-state.json.tmp-\(getpid())")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: false)
        XCTAssertFalse(store.saveNow())
        Store.closed = []
        XCTAssertNotNil(Store(directory: dir).conversation(chat.id), "這時結束，重開後聊天室不能兩個檔都沒有")

        XCTAssertTrue(store.saveNow())
        Store.closed = []
        XCTAssertEqual(Store(directory: dir).conversation(chat.id)?.title, "要搬進單字區的")
    }

    /// 暫存檔寫得成、但換不上去（檔案被鎖定）：先寫新位置、確認了才從舊位置拿掉
    func testVocabReplaceFailureNeverLosesMovedChat() throws {
        for intoVocab in [true, false] {
            let dir = try makeTempDir("vocab-replace")
            let state = dir.appendingPathComponent("state.json"), vocab = dir.appendingPathComponent("vocab-state.json")
            let store = Store(directory: dir)
            let p = store.addProject(path: dir.path)
            let mover = store.createConversation(in: p.id), stayer = store.createConversation(in: p.id)
            let home = ConvGroup(name: "首頁組")
            store.groups.append(home)
            XCTAssertNotNil(store.createVocabConversation(directory: dir.appendingPathComponent("vocab"), title: "單字一"))
            let vocabGroup = try XCTUnwrap(store.vocabGroupID)
            let both = [mover.id, stayer.id]
            store.move(intoVocab ? stayer.id : mover.id, toGroup: vocabGroup)
            XCTAssertTrue(store.saveNow())

            // 要寫入的新位置換不上去
            let locked = intoVocab ? vocab : state
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: locked.path)
            defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: locked.path) }
            store.move(mover.id, toGroup: intoVocab ? vocabGroup : home.id)
            // 同一次存檔裡還有一間往反方向搬
            store.move(stayer.id, toGroup: intoVocab ? home.id : vocabGroup)
            XCTAssertFalse(store.saveNow())
            Store.closed = []
            let reopened = Store(directory: dir)
            for id in both { XCTAssertEqual(reopened.conversations.filter { $0.id == id }.count, 1, "搬進單字區＝\(intoVocab)：\(id == mover.id ? "搬動的" : "反方向的")那間要剛好一份") }

            try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: locked.path)
            XCTAssertTrue(store.saveNow())
            Store.closed = []
            let settled = Store(directory: dir)
            for id in both { XCTAssertEqual(settled.conversations.filter { $0.id == id }.count, 1) }
            let stateIDs = try Set(XCTUnwrap((JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])?["conversations"] as? [[String: Any]]).compactMap { $0["id"] as? String })
            let vocabIDs = try Set(XCTUnwrap((JSONSerialization.jsonObject(with: Data(contentsOf: vocab)) as? [String: Any])?["conversations"] as? [[String: Any]]).compactMap { $0["id"] as? String })
            XCTAssertTrue(stateIDs.isDisjoint(with: vocabIDs), "存成之後不留重複")
        }
    }

    /// 搬回首頁：state.json 寫成了、單字區那份清不掉。重開後兩個檔都有它，要留在使用者剛搬去的首頁
    func testChatMovedHomeStaysHomeWhenVocabCleanupFails() throws {
        let dir = try makeTempDir("vocab-home")
        let vocab = dir.appendingPathComponent("vocab-state.json")
        let store = Store(directory: dir)
        let p = store.addProject(path: dir.path)
        let chat = store.createConversation(in: p.id)
        let home = ConvGroup(name: "首頁組")
        store.groups.append(home)
        XCTAssertNotNil(store.createVocabConversation(directory: dir.appendingPathComponent("vocab"), title: "單字一"))
        store.move(chat.id, toGroup: try XCTUnwrap(store.vocabGroupID))
        XCTAssertTrue(store.saveNow())
        store.move(chat.id, toGroup: home.id)
        XCTAssertFalse(store.wantsVocab(try XCTUnwrap(store.conversation(chat.id))), "測試前提：已搬回首頁")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: vocab.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: vocab.path) }
        XCTAssertFalse(store.saveNow())
        Store.closed = []
        let reopened = Store(directory: dir)
        XCTAssertEqual(reopened.conversations.filter { $0.id == chat.id }.count, 1)
        XCTAssertFalse(reopened.wantsVocab(try XCTUnwrap(reopened.conversation(chat.id))))
    }

    // MARK: - 3. 對話紀錄附加

    private func line(_ n: Int) -> Data { Data("{\"n\":\(n)}\n".utf8) }

    private func readable(_ url: URL) throws -> [Int] {
        try Data(contentsOf: url).split(separator: 10).compactMap { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["n"] as? Int }
    }

    func testAppendAfterMissingNewlineKeepsEveryRecord() throws {
        let url = try makeTempDir("append").appendingPathComponent("a.jsonl")
        let tail = Data("{\"n\":2,\"text\":\"寫到一半".utf8)
        try (line(1) + tail).write(to: url)
        Transcripts.append(line(3), to: url)
        Transcripts.append(line(4), to: url)
        XCTAssertEqual(try readable(url), [1, 3, 4])
        XCTAssertTrue(try Data(contentsOf: url).starts(with: line(1) + tail), "原本的內容一個位元組都不能少")
    }

    func testConcurrentAppendsKeepEveryLine() throws {
        let url = try makeTempDir("append-many").appendingPathComponent("a.jsonl")
        let writers = 8, each = 150
        DispatchQueue.concurrentPerform(iterations: writers) { w in
            for i in 0..<each { try? Transcripts.appendLine(line(w * each + i), to: url) }
        }
        XCTAssertEqual(try readable(url).sorted(), Array(0..<(writers * each)))
        XCTAssertFalse(try Data(contentsOf: url).starts(with: [10]))
    }

    /// 另一個寫入者（別的程序也一樣，flock 跟著開檔的那一份走）拿著鎖時要等它寫完
    func testAppendWaitsForOtherWriter() throws {
        let url = try makeTempDir("append-lock").appendingPathComponent("a.jsonl")
        try line(1).write(to: url)
        let fd = open(url.path, O_RDWR | O_APPEND)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        let done = expectation(description: "等到鎖放開才寫")
        DispatchQueue.global().async { try? Transcripts.appendLine(self.line(3), to: url); done.fulfill() }
        usleep(200_000)
        XCTAssertEqual(try readable(url), [1], "別人還在寫，不能插進去")
        let half = Data("{\"n\":2,\"text\":\"對方寫到一半".utf8)
        _ = half.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
        wait(for: [done], timeout: 5)
        XCTAssertEqual(try readable(url), [1, 3])
    }

    /// 對方一直不放鎖：等 2 秒後照樣寫，不丟這一則、不卡死，並留一筆紀錄
    func testAppendGivesUpWaitingButKeepsTheRecord() throws {
        let url = try makeTempDir("append-stuck").appendingPathComponent("a.jsonl")
        try line(1).write(to: url)
        let fd = open(url.path, O_RDWR | O_APPEND)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        let started = Date()
        try Transcripts.appendLine(line(2), to: url)
        let waited = Date().timeIntervalSince(started)
        XCTAssertGreaterThan(waited, 1.5)
        XCTAssertLessThan(waited, 6)
        XCTAssertEqual(try readable(url), [1, 2])
        XCTAssertEqual(logs.filter { $0.contains("a.jsonl") && $0.contains("鎖") }.count, 1, "\(logs)")
    }

    func testFailedAppendNeverRemovesAnything() throws {
        let url = try makeTempDir("append-full").appendingPathComponent("a.jsonl")
        // 用檔案大小上限模擬磁碟滿：真的只寫得進一部分。上限設 4 MB，不影響別的檔
        let limit = 4 * 1024 * 1024
        var original = Data(repeating: 0x20, count: limit - 12)
        original.append(Data("\n".utf8))
        try original.write(to: url)
        var previous = rlimit()
        XCTAssertEqual(getrlimit(RLIMIT_FSIZE, &previous), 0)
        let handler = signal(SIGXFSZ, SIG_IGN)
        var small = rlimit(rlim_cur: rlim_t(limit), rlim_max: previous.rlim_max)
        XCTAssertEqual(setrlimit(RLIMIT_FSIZE, &small), 0)
        Transcripts.append(Data("{\"n\":2,\"text\":\"\(String(repeating: "x", count: 200))\"}\n".utf8), to: url)
        XCTAssertEqual(setrlimit(RLIMIT_FSIZE, &previous), 0)
        signal(SIGXFSZ, handler)
        let after = try Data(contentsOf: url)
        XCTAssertTrue(after.starts(with: original), "原本的內容一個位元組都不能少")
        XCTAssertGreaterThan(after.count, original.count, "寫進去的半行留著，不截檔")
        Transcripts.append(line(3), to: url)
        XCTAssertEqual(try readable(url), [3])
    }

    func testAppleRecordAfterMissingNewlineStaysReadable() throws {
        let bridge = AppleBridge(session: UUID(), directory: NSTemporaryDirectory())
        let url = bridge.transcriptURL
        guard isInside(url, URL(fileURLWithPath: NSTemporaryDirectory())) else { return XCTFail("測試不能寫到正式資料夾：\(url.path)") }
        defer { try? FileManager.default.removeItem(at: url) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"n\":1,\"text\":\"寫到一半".utf8).write(to: url)
        XCTAssertTrue(bridge.record(["n": 2]))
        XCTAssertEqual(try readable(url), [2])
    }

    // MARK: - 4. ! 指令紀錄的備援檔

    func testBangRecoveryFileSurvivesRestart() throws {
        let chat = UUID(), name = chat.uuidString.lowercased()
        let root = try XCTUnwrap(ClaudeTestRoots.unitRoot)
        guard isInside(BangStore.dir, root) else { return XCTFail("測試不能寫到正式資料夾：\(BangStore.dir.path)") }
        addTeardownBlock {
            for file in (try? FileManager.default.contentsOfDirectory(atPath: BangStore.dir.path)) ?? [] where file.hasPrefix(name) {
                try? FileManager.default.removeItem(at: BangStore.dir.appendingPathComponent(file))
            }
        }
        let main = BangStore.dir.appendingPathComponent(name + ".json")
        let recovery = BangStore.dir.appendingPathComponent(name + ".recovery.json")
        try FileManager.default.createDirectory(at: BangStore.dir, withIntermediateDirectories: true)
        let broken = Data("[{壞掉".utf8)
        try broken.write(to: main)
        func run(_ cmd: String) -> [String] {       // 一次「開 App → 跑一個指令 → 結束」
            var all = BangStore.load(chat)
            all.append(BangRecord(id: UUID().uuidString, cmd: cmd, cwd: "/", at: Date(), status: "done"))
            BangStore.save(chat, all)
            return BangStore.load(chat).map(\.cmd)
        }
        _ = run("第一次啟動")
        XCTAssertEqual(run("第二次啟動"), ["第一次啟動", "第二次啟動"])
        XCTAssertEqual(try Data(contentsOf: main), broken, "壞掉的主檔原樣留著")
        XCTAssertTrue(BangStore.hasUnreadableFile(chat))

        // 備援檔也壞了：另存一份再用，不直接蓋掉
        try broken.write(to: recovery)
        XCTAssertEqual(run("第三次啟動"), ["第三次啟動"])
        let aside = try FileManager.default.contentsOfDirectory(atPath: BangStore.dir.path).filter { $0.hasPrefix(name + ".recovery.json.讀不到-") }
        XCTAssertEqual(aside.count, 1)
    }

    // MARK: - 6. 全新安裝的舊名連結

    func testFreshInstallLinksLegacyNameSoScriptsShareOneFolder() throws {
        let root = try makeTempDir("fresh")
        func start() -> DataFolderMigration.Outcome {
            DataFolderMigration.migrate(appSupportRoot: root, configuredFolderName: "NewFolderForTest", isPublic: false, isUnitTest: false, hasStateDir: false)
        }
        XCTAssertEqual(start().status, .freshInstall)
        // 外部腳本（codenv-todo）在第一次執行期間用舊名寫看板
        let legacy = root.appendingPathComponent("AI 工作台", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: legacy.appendingPathComponent("collab.json"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("NewFolderForTest/collab.json").path), "App 要看得到腳本寫的看板")
        XCTAssertEqual(start().status, .alreadyMigrated)
    }

    // MARK: - 8. vocab-state.json 局部損壞

    func testOneBrokenVocabChatDoesNotDropTheOthers() throws {
        let dir = try makeTempDir("vocab-partial")
        let store = Store(directory: dir)
        let folder = dir.appendingPathComponent("vocab")
        let v1 = try XCTUnwrap(store.createVocabConversation(directory: folder, title: "單字一"))
        let v2 = try XCTUnwrap(store.createVocabConversation(directory: folder, title: "單字二"))
        XCTAssertTrue(store.saveNow())
        let url = dir.appendingPathComponent("vocab-state.json")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var chats = try XCTUnwrap(object["conversations"] as? [[String: Any]])
        let broken = try XCTUnwrap(chats.firstIndex { $0["id"] as? String == v2.id.uuidString })
        chats[broken]["title"] = 123
        object["conversations"] = chats
        let bytes = try JSONSerialization.data(withJSONObject: object)
        try bytes.write(to: url)

        Store.closed = []
        let reloaded = Store(directory: dir)
        XCTAssertEqual(reloaded.conversation(v1.id)?.title, "單字一", "只有一段壞掉，其他的要留著")
        XCTAssertNil(reloaded.conversation(v2.id))
        let backup = try XCTUnwrap(reloaded.vocabBackupFilename)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(backup)), bytes)
        XCTAssertTrue(reloaded.startupProblem?.contains(backup) == true, "要告訴使用者副本在哪：\(reloaded.startupProblem ?? "沒有提示")")
        XCTAssertNotNil(reloaded.startupTitle, "預設標題是「這次不會存檔」，這裡不適用")
        XCTAssertFalse(reloaded.isSaveProtected)

        XCTAssertTrue(reloaded.saveNow())
        Store.closed = []
        XCTAssertNotNil(Store(directory: dir).conversation(v1.id))

        // 副本存不成：進保護，之後怎麼存檔都不能動到原檔
        try bytes.write(to: url)
        try setMode(0o555, dir)
        Store.closed = []
        let protected = Store(directory: dir)
        try setMode(0o755, dir)
        XCTAssertNil(protected.vocabBackupFilename)
        XCTAssertTrue(protected.isVocabSaveProtected)
        XCTAssertNotNil(protected.conversation(v1.id))
        XCTAssertTrue(protected.saveNow())
        XCTAssertEqual(try Data(contentsOf: url), bytes, "沒有副本就不准覆寫原檔")
    }
}
