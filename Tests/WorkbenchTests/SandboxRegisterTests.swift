import Foundation
import XCTest
@testable import Workbench

/// 沙盒名冊：聊天室關掉沙盒、改名、換對話編號、封存、刪除之後，還認得出它的內容是沙盒裡的；
/// 以及每個會把內容交出去的地方，都是問名冊加現在的清單。
final class SandboxRegisterTests: XCTestCase {
    private var logs: [String] = []
    private var reviewed: [String] = []
    private var oldPref = true
    private let oldPrepare = Handoff.prepareSandbox

    override func setUp() {
        super.setUp()
        logs = []; reviewed = []
        oldPref = Prefs.shared.e4bDailyReviewEnabled
        Prefs.shared.e4bDailyReviewEnabled = true
        EventLog.testSink = { [weak self] category, message in DispatchQueue.main.async { self?.logs.append("\(category)|\(message)") } }
        E4BReview.testSend = { [weak self] in self?.reviewed.append($0) }
        ArchiveReadme.resetStateForTest()
        Store.closed = []
    }

    override func tearDown() {
        E4BReview.testSend = nil
        ArchiveReadme.resetStateForTest()
        Handoff.prepareSandbox = oldPrepare
        Handoff.unitTestCLI = nil
        EventLog.testSink = nil
        Prefs.shared.e4bDailyReviewEnabled = oldPref
        Store.closed = []
        super.tearDown()
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sandbox-register-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func makeStore(_ dir: URL, title: String = "機密討論", sandbox: Bool) throws -> (store: Store, chat: Conversation) {
        let store = Store(directory: dir)
        let project = store.addProject(path: dir.appendingPathComponent("專案").path)
        let chat = store.createConversation(in: project.id)
        store.rename(chat.id, to: title, byUser: true)
        store.setSandbox(chat.id, sandbox)
        return (store, try XCTUnwrap(store.conversation(chat.id)))
    }

    private func saved(_ dir: URL) throws -> [String: [String: [String]]] {
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent(SandboxRegister.filename))) as? [String: Any]
        XCTAssertEqual(root?["version"] as? Int, 1)
        return try XCTUnwrap(root?["chats"] as? [String: [String: [String]]])
    }

    private func wait(_ what: String, until done: () -> Bool) {
        let limit = Date().addingTimeInterval(20)
        while !done(), Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(done(), what)
    }

    private func drainMain() {
        let done = expectation(description: "main")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    // MARK: 名冊本身

    func testRegisterOnlyGrows() throws {
        let dir = try tempDir()
        let (store, chat) = try makeStore(dir, sandbox: true)
        let key = chat.id.uuidString.lowercased(), first = chat.claudeSession.uuidString.lowercased(), second = UUID()
        XCTAssertEqual(try saved(dir)[key]?["sessions"], [first], "開沙盒當下就要在磁碟上")
        let i = try XCTUnwrap(store.conversations.firstIndex { $0.id == chat.id })
        store.conversations[i].claudeSession = second       // 接手後換了編號（Workspace 的 onForked）
        store.rename(chat.id, to: "換 名字", byUser: true)
        store.setSandbox(chat.id, false)
        let third = UUID()      // 關掉沙盒再換編號：前面的內容會一起複製過去
        store.conversations[i].claudeSession = third
        store.rename(chat.id, to: "關掉之後的名字", byUser: true)
        store.setArchived(chat.id, true, quiet: true)
        store.removeConversation(chat.id)
        let entry = try XCTUnwrap(try saved(dir)[key])
        XCTAssertEqual(Set(entry["sessions"] ?? []), [first, second.uuidString.lowercased(), third.uuidString.lowercased()])
        XCTAssertTrue(Set(entry["drafts"] ?? []).isSuperset(of: ["機密討論", "換_名字", "關掉之後的名字"]), "\(entry)")
        XCTAssertTrue(store.saveNow())
        // 刪掉的聊天室不在清單上，直接問一定是「不知道」：用對話編號匯入回來，才看得出名冊有沒有讀進來
        let reopened = Store(directory: dir), others = [first, second.uuidString, third.uuidString, UUID().uuidString].compactMap(UUID.init(uuidString:))
        let back = reopened.importSessions(others.map { ExternalSession(id: $0, cwd: dir.path, title: "匯入", titleIsCustom: false, modified: Date(), size: 1) })
        XCTAssertEqual(back.map { reopened.sandboxStatus($0) }, [.yes, .yes, .yes, .no], "重開也認得，沒記過的不受影響")
        let mode = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(SandboxRegister.filename).path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
    }

    func testNormalChatsStayOutButTheFileExists() throws {
        let dir = try tempDir()
        let (store, chat) = try makeStore(dir, sandbox: false)
        XCTAssertEqual(try saved(dir).count, 0, "沒有沙盒聊天室也要有檔，指令列才分得出名冊是不是不見了")
        XCTAssertFalse(store.isSandboxed(chat.id))
        XCTAssertTrue(store.isSandboxed(UUID()), "不認得的一律當成是")
    }

    /// 刪掉的沙盒聊天室，紀錄檔還在 ~/.claude，可以再匯入成一間新的一般聊天室
    func testDeletedSandboxChatImportedAgainIsStillSandboxed() throws {
        let dir = try tempDir()
        let (store, chat) = try makeStore(dir, sandbox: true)
        store.removeConversation(chat.id)
        func importChat(_ session: UUID) throws -> UUID {
            try XCTUnwrap(store.importSessions([ExternalSession(id: session, cwd: dir.path, title: "匯入", titleIsCustom: false, modified: Date(), size: 1)]).first)
        }
        let again = try importChat(chat.claudeSession), other = try importChat(UUID())
        XCTAssertTrue(store.isSandboxed(again))
        XCTAssertFalse(store.isSandboxed(other), "其他匯入的不受影響")
        let copy = UUID()       // 在這裡接手：複製成新的對話編號
        let i = try XCTUnwrap(store.conversations.firstIndex { $0.id == again })
        store.conversations[i].claudeSession = copy
        XCTAssertTrue(store.isSandboxed(again))
        XCTAssertTrue(try saved(dir)[again.uuidString.lowercased()]?["sessions"]?.contains(copy.uuidString.lowercased()) == true)
        XCTAssertNil(try saved(dir)[other.uuidString.lowercased()])
    }

    /// 舊版 codenv 開的沙盒只在 state.json 裡：新版一開就補記
    func testChatsSandboxedByOlderVersionAreAddedOnLaunch() throws {
        let dir = try tempDir()
        let (store, chat) = try makeStore(dir, sandbox: true)
        XCTAssertTrue(store.saveNow())
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(SandboxRegister.filename))
        _ = Store(directory: dir)
        XCTAssertNotNil(try saved(dir)[chat.id.uuidString.lowercased()])
    }

    func testUnreadableRegisterIsKeptAndReported() throws {
        for broken in ["{壞掉", "", "{\"version\":2,\"chats\":{}}", "{\"version\":1,\"chats\":{\"不是編號\":{\"sessions\":[],\"drafts\":[]}}}"] {
            let (store, dir) = try unreadableStore(broken)
            let url = dir.appendingPathComponent(SandboxRegister.filename)
            let chat = store.createConversation(in: store.projects[0].id), box = store.createConversation(in: store.projects[0].id)
            store.setSandbox(box.id, true)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), broken, "裡面可能有已經刪掉的，不能蓋掉")
            XCTAssertTrue(store.startupProblem?.contains("沙盒名冊") == true)
            XCTAssertEqual(store.startupTitle, "沙盒名冊有問題", "標題不能說成設定檔不會存檔")
            XCTAssertNotNil(store.sandboxRegister.blocker(try XCTUnwrap(store.conversation(box.id))))
            XCTAssertEqual(store.sandboxStatus(box.id), .yes)
            XCTAssertEqual(store.sandboxStatus(chat.id), .unknown)
            XCTAssertTrue(store.saveNow(), "其他設定照常存檔")
        }
    }

    private func unreadableStore(_ content: String = "{壞掉") throws -> (Store, URL) {
        let dir = try tempDir()
        try Data(content.utf8).write(to: dir.appendingPathComponent(SandboxRegister.filename))
        let store = Store(directory: dir)
        _ = store.addProject(path: dir.appendingPathComponent("專案").path)
        return (store, dir)
    }

    /// 名冊讀不懂：每個把內容交出去的地方都當成沙盒；一般聊天室本身照常開、照常建
    func testUnreadableRegisterStopsEveryOutlet() throws {
        let (store, dir) = try unreadableStore()
        let chat = store.createConversation(in: store.projects[0].id)
        XCTAssertNil(store.conversation(chat.id)?.sandbox, "一般聊天室不會變成沙盒聊天室")
        let file = dir.appendingPathComponent("交接.md")
        try Data("內容".utf8).write(to: file)
        store.reviewHandoff(file, of: chat)
        XCTAssertEqual(reviewed, [])
        let board = CollabBoardModel()
        board.collabFileOverride = dir.appendingPathComponent("collab.json")
        XCTAssertFalse(store.submitMemoryProposals([.init(title: "標題", content: "內容", source: "原話")], of: chat, board: board))
        XCTAssertNotNil(store.sandboxHandoffBlockReason(for: chat), "App 的交接：開始、送出前、收尾都問這裡")
        var st = SprintState(); st.convID = chat.id.uuidString; st.summary = "舊的"; st.summaryAuto = true
        XCTAssertEqual(SprintCheck.closingSummary(st, in: store) { XCTFail("連讀都不要讀"); return "內容" }, SprintCheck.sandboxSummary)
        XCTAssertEqual(SprintCheck.statusSummary(st, in: store), SprintCheck.sandboxSummary)
        XCTAssertTrue(SprintCheck.isSandboxed(st, in: store))
        try assertArchiveStaysInside(store, chat)
        let (fine, normal) = try makeStore(try tempDir(), sandbox: false)
        XCTAssertNil(fine.sandboxHandoffBlockReason(for: normal), "對照組")
        XCTAssertEqual(fine.sandboxStatus(normal.id), .no)
    }

    /// 寫不進去：告訴使用者一次、不讓沙盒啟動；能寫了就自己補上
    func testWriteFailureIsReportedOnceAndRetried() throws {
        let dir = try tempDir()
        let (store, chat) = try makeStore(dir, sandbox: false)
        var told: [String] = []
        var shows = false
        store.onSandboxRegisterProblem = { told.append($0); return shows }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        let before = store.sandboxRegister.writeAttempts
        store.setSandbox(chat.id, true)
        XCTAssertEqual(told.count, 1, "\(told)")
        shows = true
        for n in 0..<20 { store.setTopic(chat.id, "別的改動\(n)", byUser: true) }
        XCTAssertEqual(store.sandboxRegister.writeAttempts, before + 1, "名單沒變就不重試，不然每點一次聊天室都卡一下")
        XCTAssertEqual(told.count, 2, "第一次被別的視窗擋住，再講一次；講過就不再講")
        XCTAssertTrue(told.first?.contains("寫不進去") == true)
        store.recordSandboxChats(retry: true)       // 每 30 秒的那次
        XCTAssertEqual(store.sandboxRegister.writeAttempts, before + 2)
        XCTAssertEqual(told.count, 2)

        let session = ChatSession(claudeSession: chat.claudeSession, directory: dir.path)
        session.accountStore = store
        session.accountConversationID = chat.id
        session.sandboxed = true
        var said: [String] = []
        session.onLine = { _, o in if let r = o["result"] as? String { said.append(r) } }
        XCTAssertFalse(session.start())
        drainMain()
        XCTAssertTrue(said.contains { $0.contains("沙盒名冊") }, "\(said)")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        XCTAssertNil(store.sandboxRegister.blocker(try XCTUnwrap(store.conversation(chat.id))))
        XCTAssertNotNil(try saved(dir)[chat.id.uuidString.lowercased()])
    }

    /// 名冊讀不懂、聊天室又開著沙盒：交接在開始前就擋，不要寫完才發現新聊天室開不起來。指令列也講同一個原因，不叫人改去右鍵
    func testUnreadableRegisterBlocksHandoffOfSandboxedChatUpFront() throws {
        for broken in [true, false] {
            let dir = try tempDir()
            if broken { try Data("{壞掉".utf8).write(to: dir.appendingPathComponent(SandboxRegister.filename)) }
            let store = Store(directory: dir), root = ConvGroup(name: "總指揮組")
            store.groups = [root]
            let project = Project(name: "test", path: dir.path, groupID: root.id)
            store.projects = [project]
            var chief = Conversation(projectID: project.id, title: "總指揮"); chief.groupID = root.id
            var box = Conversation(projectID: project.id, title: "密室"); box.groupID = root.id; box.sandbox = true
            store.conversations = [chief, box]
            store.sessions = [SessionLayout(name: "測試總指揮", windows: [], groups: [root.id], chief: chief.id)]
            XCTAssertEqual(store.sandboxStatus(box.id), .yes)
            XCTAssertEqual(store.sandboxHandoffBlockReason(for: box)?.contains("沙盒名冊讀不懂"), broken ? true : nil)
            let info = store.commanderHandoffInfo(caller: chief.id.uuidString, target: "密室")
            XCTAssertEqual(info["ok"] as? Bool, false)
            let error = try XCTUnwrap(info["error"] as? String)
            XCTAssertEqual(error.contains("沙盒名冊讀不懂"), broken, error)
            XCTAssertEqual(error.contains("右鍵"), !broken, error)
        }
    }

    /// 平常點聊天室、改說明、換順序都不碰名冊
    func testUnchangedListDoesNotTouchTheDisk() throws {
        let (store, chat) = try makeStore(try tempDir(), sandbox: true)
        let before = store.sandboxRegister.writeAttempts
        for n in 0..<50 { store.setTopic(chat.id, "說明\(n)", byUser: true) }
        XCTAssertEqual(store.sandboxRegister.writeAttempts, before)
        store.rename(chat.id, to: "新名字", byUser: true)
        XCTAssertEqual(store.sandboxRegister.writeAttempts, before + 1)
    }

    /// 沒接上聊天室清單就沒辦法記名冊：不能因此跳過檢查照樣啟動
    func testSandboxWithoutAChatDoesNotStart() throws {
        let (store, _) = try makeStore(try tempDir(), sandbox: true)
        for id in [nil, UUID()] as [UUID?] {
            let session = ChatSession(claudeSession: UUID(), directory: store.directory.path)
            session.accountStore = id == nil ? nil : store
            session.accountConversationID = id
            session.sandboxed = true
            var said: [String] = []
            session.onLine = { _, o in if let r = o["result"] as? String { said.append(r) } }
            XCTAssertFalse(session.start())
            drainMain()
            XCTAssertTrue(said.contains { $0.contains("找不到這段聊天室") }, "\(said)")
        }
    }

    // MARK: 寫入

    func testBackupTakesOverWhenTheRegisterIsDamaged() throws {
        for damage in ["", "{壞掉", nil] as [String?] {
            let dir = try tempDir(), url = dir.appendingPathComponent(SandboxRegister.filename), bak = url.appendingPathExtension("bak")
            let (store, chat) = try makeStore(dir, sandbox: true)
            XCTAssertEqual(try Data(contentsOf: url), try Data(contentsOf: bak), "兩份要一樣")
            store.removeConversation(chat.id)
            XCTAssertTrue(store.saveNow())
            if let damage { try Data(damage.utf8).write(to: url) } else { try FileManager.default.removeItem(at: url) }
            let reopened = Store(directory: dir)
            XCTAssertNil(reopened.startupProblem)
            XCTAssertNotNil(try saved(dir)[chat.id.uuidString.lowercased()], "刪掉的那間還記得")
            let aside = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains("讀不到") }
            XCTAssertEqual(aside.count, damage == nil ? 0 : 1, "壞的那份另外留著")
        }
    }

    func testRegisterDoesNotFollowLinks() throws {
        let dir = try tempDir(), url = dir.appendingPathComponent(SandboxRegister.filename), outside = try tempDir().appendingPathComponent("別的檔")
        try Data("{\"version\":1,\"chats\":{}}".utf8).write(to: outside)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: outside.path)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: outside)
        XCTAssertTrue(Store(directory: dir).sandboxRegister.unreadable, "被換成捷徑：不讀")
        try FileManager.default.removeItem(at: url)
        let (store, chat) = try makeStore(dir, sandbox: false)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: outside)
        store.setSandbox(chat.id, true)
        XCTAssertNil(store.sandboxRegister.problem)
        XCTAssertNotNil(try saved(dir)[chat.id.uuidString.lowercased()])
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "{\"version\":1,\"chats\":{}}", "不能寫到捷徑指的檔")
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: outside.path)[.posixPermissions] as? NSNumber)?.intValue, 0o644)
    }

    /// 兩個 codenv 用同一個資料夾：後寫的不能蓋掉先寫的
    func testTwoWritersKeepBoth() throws {
        let dir = try tempDir()
        let (a, first) = try makeStore(dir, sandbox: false)
        let b = Store(directory: dir)
        let second = b.createConversation(in: b.addProject(path: dir.path).id)
        a.setSandbox(first.id, true)
        b.setSandbox(second.id, true)
        XCTAssertEqual(Set(try saved(dir).keys), [first.id.uuidString.lowercased(), second.id.uuidString.lowercased()])
    }

    // MARK: 接手

    /// 沙盒關掉之後才交接：摘要照樣在沙盒裡寫，新的聊天室照使用者的設定不包沙盒，但內容仍算沙盒的
    func testHandoffAfterTurningItOffStaysInTheRegister() throws {
        let dir = try tempDir()
        let (store, old) = try makeStore(dir, sandbox: true)
        store.setSandbox(old.id, false)
        XCTAssertEqual(store.sandboxStatus(old.id), .yes)
        XCTAssertNil(store.sandboxHandoffBlockReason(for: old), "名冊讀得懂：可以交接")
        let new = store.createConversation(in: old.projectID)
        XCTAssertEqual(store.sandboxStatus(new.id), .no)
        store.inheritHandoffFields(from: try XCTUnwrap(store.conversation(old.id)), to: new.id)
        XCTAssertNil(store.conversation(new.id)?.sandbox)
        XCTAssertEqual(store.sandboxStatus(new.id), .yes)
        XCTAssertNotNil(try saved(dir)[new.id.uuidString.lowercased()])

        // 送達前的那幾十秒裡才開沙盒的：收尾時補記
        let (late, source) = try makeStore(try tempDir(), sandbox: false)
        let next = late.createConversation(in: source.projectID)
        late.inheritHandoffFields(from: source, to: next.id)
        XCTAssertEqual(late.sandboxStatus(next.id), .no)
        late.setSandbox(source.id, true)
        late.completeHandoffFields(from: source.id, to: next.id)
        XCTAssertEqual(late.sandboxStatus(next.id), .yes)
    }

    /// 總指揮開同名的聊天室：設定照抄（關掉的就不包），名冊跟著記
    func testSameNameSuccessorIsRecorded() throws {
        for turnedOff in [false, true] {
            let dir = try tempDir(), store = Store(directory: dir)
            let root = ConvGroup(name: "總指揮組")
            store.groups = [root]
            let project = Project(name: "test", path: dir.path, groupID: root.id)
            store.projects = [project]
            var chief = Conversation(projectID: project.id, title: "總指揮"); chief.groupID = root.id
            var old = Conversation(projectID: project.id, title: "密室"); old.groupID = root.id; old.sandbox = true
            store.conversations = [chief, old]
            store.sessions = [SessionLayout(name: "測試總指揮", windows: [], groups: [root.id], chief: chief.id)]
            if turnedOff { store.setSandbox(old.id, false) }
            store.setArchived(old.id, true, quiet: true)
            let made = store.commanderCreate(caller: chief.id.uuidString, name: "密室", dir: nil, permissionOverrides: Store.CommanderPermissionOverrides())
            let new = try XCTUnwrap(made.conversation, "\(made.reply)")
            XCTAssertEqual(new.sandbox, turnedOff ? nil : true)
            XCTAssertEqual(store.sandboxStatus(new.id), .yes)
            let other = store.commanderCreate(caller: chief.id.uuidString, name: "別間", dir: nil, permissionOverrides: Store.CommanderPermissionOverrides())
            XCTAssertEqual(store.sandboxStatus(try XCTUnwrap(other.conversation).id), .no)
        }
    }

    func testDeletedRegisterIsRewrittenBeforeStart() throws {
        let dir = try tempDir()
        let (store, chat) = try makeStore(dir, sandbox: true)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(SandboxRegister.filename))
        XCTAssertNil(store.sandboxRegister.blocker(chat))
        XCTAssertNotNil(try saved(dir)[chat.id.uuidString.lowercased()])
    }

    // MARK: 每日檢討、記憶提議

    /// 寫交接的那幾分鐘裡開了沙盒、關了沙盒、刪了聊天室：都用現在的狀態
    func testDailyReviewUsesCurrentState() throws {
        let dir = try tempDir(), file = dir.appendingPathComponent("交接.md")
        try Data("機密內容".utf8).write(to: file)
        typealias Case = (name: String, change: (Store, UUID) -> Void, sends: Int)
        let cases: [Case] = [("沒變", { _, _ in }, 1), ("中途開沙盒", { $0.setSandbox($1, true) }, 0),
                             ("開了又關", { $0.setSandbox($1, true); $0.setSandbox($1, false) }, 0), ("中途刪掉", { $0.removeConversation($1) }, 0)]
        for c in cases {
            reviewed = []
            let (store, source) = try makeStore(try tempDir(), sandbox: false)
            c.change(store, source.id)
            store.reviewHandoff(file, of: source)
            XCTAssertEqual(reviewed.count, c.sends, c.name)
        }
    }

    func testMemoryProposalsOfSandboxChatStayOffTheBoard() throws {
        let dir = try tempDir()
        let board = CollabBoardModel()
        board.collabFileOverride = dir.appendingPathComponent("collab.json")
        board.refreshAfterEdit = false
        let wrote = expectation(description: "一般聊天室的提議")
        var writes = 0
        board.onEditComplete = { _ in writes += 1; if writes == 1 { wrote.fulfill() } }
        let (store, box) = try makeStore(try tempDir(), sandbox: false)
        store.setSandbox(box.id, true)
        XCTAssertFalse(store.submitMemoryProposals([.init(title: "機密標題", content: "機密內容", source: "原話")], of: box, board: board))
        let (other, normal) = try makeStore(try tempDir(), title: "一般", sandbox: false)
        XCTAssertTrue(other.submitMemoryProposals([.init(title: "一般標題", content: "一般內容", source: "原話")], of: normal, board: board))
        wait(for: [wrote], timeout: 5)
        drainMain()
        board.onEditComplete = nil
        let text = try String(contentsOf: dir.appendingPathComponent("collab.json"), encoding: .utf8)
        XCTAssertTrue(text.contains("一般標題"))
        XCTAssertFalse(text.contains("機密"), "看板任何 AI 都讀得到")
        XCTAssertTrue(logs.contains { $0.contains("1 條記憶提議沒有放看板") }, "\(logs)")
    }

    /// 不放看板也不能弄丟：留在交接文字裡
    func testSandboxHandoffKeepsProposalsInTheText() throws {
        let dir = try tempDir(), claude = dir.appendingPathComponent("claude")
        let raw = "交接內容\\n\\n\(Handoff.proposalMarker)\\n標題｜內容｜出處"
        try Data("#!/bin/sh\nprintf '%s' '{\"result\":\"\(raw)\",\"is_error\":false}'\n".utf8).write(to: claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        Handoff.unitTestCLI = claude.path
        Handoff.prepareSandbox = { _ in .success(.init(prefix: ["/usr/bin/env"], env: [:], longLived: true)) }
        // 看的是放不放得進看板，不是開工時的旗標：寫交接的途中才開沙盒，兩邊都不能弄丟
        for (sandbox, taken) in [(true, false), (false, true), (false, false)] {
            var text: String?, proposals = 0
            Handoff.write(session: UUID(), directory: dir.path, model: nil, effort: nil, sandbox: sandbox, proposals: { proposals += $0.count; return taken }) { if case .success(let t) = $0 { text = t } }
            wait("交接寫好") { text != nil }
            XCTAssertEqual(proposals, 1)
            XCTAssertEqual(text?.contains("標題｜內容｜出處"), !taken)
        }
    }

    // MARK: 衝刺總結

    func testSprintSummaryNeverQuotesSandboxChat() throws {
        let (store, chat) = try makeStore(try tempDir(), sandbox: false)
        var st = SprintState()
        st.convID = chat.id.uuidString
        XCTAssertEqual(SprintCheck.closingSummary(st, in: store) { "最後回覆" }, "最後回覆")
        XCTAssertTrue(SprintCheck.closingSummary(st, in: store) { nil }.contains("沒有交總結"))
        st.summary = "舊的自動總結"; st.summaryAuto = true
        XCTAssertEqual(SprintCheck.statusSummary(st, in: store), "舊的自動總結")

        store.setSandbox(chat.id, true)
        store.setSandbox(chat.id, false)
        for removed in [false, true] {
            if removed { store.removeConversation(chat.id) }
            XCTAssertEqual(SprintCheck.closingSummary(st, in: store) { XCTFail("連讀都不要讀"); return "機密" }, "沙盒聊天室，請自己打開看")
            XCTAssertEqual(SprintCheck.statusSummary(st, in: store), "沙盒聊天室，請自己打開看", "以前抓下來存著的也不給")
        }
        st.summaryAuto = false
        XCTAssertEqual(SprintCheck.statusSummary(st, in: store), "舊的自動總結", "它自己交的照給")
        st.summaryAuto = true; st.summary = ""
        XCTAssertEqual(SprintCheck.statusSummary(st, in: store), "", "沒有總結就是沒有")
    }

    // MARK: 沙盒關掉之後

    func testArchiveSummaryStaysInSandboxAfterTurningItOff() throws {
        let (store, chat) = try makeStore(try tempDir(), sandbox: true)
        store.setSandbox(chat.id, false)
        try assertArchiveStaysInside(store, chat)
    }

    private func assertArchiveStaysInside(_ store: Store, _ chat: Conversation) throws {
        ArchiveReadme.testOutputDirectory = store.directory.appendingPathComponent("out")
        let transcript = ContextMonitor.transcript(chat, path: store.workingDirectory(for: chat))
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: transcript.deletingLastPathComponent()) }
        try Data("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"機密內容\"}}\n{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"好\"}]}}\n".utf8).write(to: transcript)
        var outside = 0
        ArchiveReadme.testSummarizeHandler = { _, _, done in outside += 1; done("## 摘要", nil) }
        Handoff.prepareSandbox = { _ in .failure(.text("找不到 nono")) }
        store.setArchived(chat.id, true)
        wait("要收尾") { !ArchiveReadme.hasInFlightForTest(chat.id) }
        XCTAssertEqual(outside, 0, "前面的內容還是沙盒裡的")
        XCTAssertNil(store.conversation(chat.id)?.sandbox, "不能順手把沙盒又打開")
    }

    /// 直接讀「目前要不要包沙盒跑」的行數（逐處理由在交件檔的呼叫處表）
    private static let readsOfTheSetting = [
        "Archive.swift": 2, "ArchiveReadme.swift": 2, "ChatPane.swift": 1, "ChatSession.swift": 2, "ClaudeAccountManager.swift": 1, "CommanderTeam.swift": 4,
        "HandoffFields.swift": 1, "MainWindow.swift": 1, "RightPanelView.swift": 1, "Sidebar.swift": 2, "Workspace.swift": 4]

    // MARK: 呼叫端接線（主視窗在單元測試開不起來，改檢查原始碼）

    func testCallersGoThroughTheRegister() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Workbench")
        func text(_ name: String) throws -> String { try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8) }
        for file in try FileManager.default.contentsOfDirectory(atPath: sources.path) where file.hasSuffix(".swift") && !["SandboxRegister.swift", "TestHarness.swift"].contains(file) {
            let body = try text(file)
            XCTAssertFalse(body.contains("E4BReview.review("), "\(file)：每日檢討要走 Store.reviewHandoff")
            XCTAssertFalse(body.contains("MemoryAdvice.submit("), "\(file)：記憶提議要走 Store.submitMemoryProposals")
            XCTAssertFalse(body.contains("sandboxRegister.contains"), "\(file)：要走 Store.isSandboxed")
            let lines = body.components(separatedBy: "\n").filter { $0.range(of: #"\.sandbox\b(?!:)"#, options: .regularExpression) != nil && !$0.contains("p.sandbox") }.count
            XCTAssertEqual(lines, Self.readsOfTheSetting[file] ?? 0, "\(file)：直接讀 Conversation.sandbox 的行數變了。那是「目前要不要包沙盒跑」；要決定內容能不能交出去的，用 Store.isSandboxed。確定是前者再改這張表")
        }
        let main = try text("MainWindow.swift"), sprint = try text("SprintWiring.swift")
        XCTAssertTrue(main.contains("self.store.reviewHandoff(file, of: c)"))
        XCTAssertTrue(main.contains("sandbox: store.isSandboxed(c.id), proposals: { [weak self] in self?.store.submitMemoryProposals($0, of: c) ?? false })"))
        XCTAssertTrue(main.contains("guard !store.isSandboxed(c.id), !background, directory"))
        XCTAssertTrue(main.contains("store.vocabHandoffBlockReason(for: c) ?? store.sandboxHandoffBlockReason(for: c)"))
        XCTAssertTrue(main.contains("store.onSandboxRegisterProblem ="))
        XCTAssertTrue(sprint.contains("private var sandboxed: Bool { SprintCheck.isSandboxed(sprint.state, in: store) }"))
        XCTAssertTrue(sprint.contains("sandboxed: { [weak self] in self?.sandboxed ?? true }"))
        XCTAssertTrue(sprint.contains("sandboxed: sandboxed, now: Date())"))
        XCTAssertEqual(sprint.components(separatedBy: "lastReply(of: ").count - 1, 1, "抓最後回覆只有 closingSummary 那一處")
        XCTAssertTrue(sprint.contains("SprintCheck.closingSummary(st, in: store) { lastReply(of: c) }"))
        XCTAssertTrue(sprint.contains("SprintCheck.statusSummary(st, in: store)"))
    }
}
