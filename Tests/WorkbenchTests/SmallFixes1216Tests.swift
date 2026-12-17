import AppKit
import XCTest
@testable import Workbench

/// 12/16 三個小修：
/// 1. 背景工作剛做完、claude 還沒吐首字時，不在版面上的聊天室不能被收掉；
/// 2. 閒置時經使用者確認的「全部不問」被拒（啟動時沒帶旗標）→ 關掉程序，下一則用該模式開；
/// 3. 沒有明確上限或常駐伺服器的背景指令不畫進度條。
final class SmallFixes1216Tests: XCTestCase {
    override func setUp() {
        super.setUp()
        EventLog.testSink = { _, _ in }
    }

    override func tearDown() {
        EventLog.testSink = nil
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("small1216-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func theme() -> Theme {
        Theme(font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
              boldFont: NSFont.monospacedSystemFont(ofSize: 14, weight: .bold),
              lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark)
    }

    private func feed(_ session: ChatSession, _ obj: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        session.processClaudeEvent(line: String(decoding: data, as: UTF8.self), event: obj)
    }

    // MARK: - 1. 背景工作做完到下一輪開始之間

    private func backgroundChanged(_ ids: [String]) -> [String: Any] {
        ["type": "system", "subtype": "background_tasks_changed",
         "tasks": ids.map { ["task_id": $0, "task_type": "local_bash", "description": "背景工作"] }]
    }

    @MainActor
    private func makeUnplacedChat() throws -> (ws: Workspace, id: UUID, pane: ChatPane) {
        _ = NSApplication.shared
        let dir = try makeTempDir()
        let store = Store(directory: dir)
        let project = store.addProject(path: dir.path)
        let conv = store.createConversation(in: project.id)
        store.sessions = []
        let ws = Workspace(store: store, theme: theme())
        let pane = try XCTUnwrap(ws.pane(for: try XCTUnwrap(store.conversation(conv.id))) as? ChatPane)
        pane.jsEvaluatorForTest = { _ in }
        pane.persistOwnActivityHandler = { _, _ in }
        pane.session.isRunningForTest = true
        addTeardownBlock { @MainActor in
            SessionActivity.shared.clear(conv.id)
            ws.close(conv.id)
        }
        return (ws, conv.id, pane)
    }

    @MainActor
    func testUnplacedChatIsKeptWhileBackgroundListJustEmptied() throws {
        let (ws, id, pane) = try makeUnplacedChat()
        try feed(pane.session, backgroundChanged(["t1"]))
        ws.releaseUnplaced()
        XCTAssertNotNil(ws.panes[id], "背景工作還在跑時本來就不收")

        try feed(pane.session, backgroundChanged([]))
        ws.releaseUnplaced()
        XCTAssertNotNil(ws.panes[id], "背景清單剛變空、claude 還沒開始下一輪，不能收掉程序")
    }

    @MainActor
    func testUnplacedChatIsKeptRightAfterTaskNotification() throws {
        let (ws, id, pane) = try makeUnplacedChat()
        try feed(pane.session, ["type": "system", "subtype": "task_notification", "task_id": "t1", "status": "completed"])
        XCTAssertEqual(pane.session.status, .idle, "通知本身不算模型開工")
        ws.releaseUnplaced()
        XCTAssertNotNil(ws.panes[id], "剛收到背景通知，不能收掉程序")
    }

    @MainActor
    func testBackgroundGraceExpiresThenChatIsReleased() throws {
        let (ws, id, pane) = try makeUnplacedChat()
        var uptime: TimeInterval = 1_000
        pane.session.uptimeProvider = { uptime }
        pane.session.backgroundFollowUpGrace = 30
        try feed(pane.session, backgroundChanged(["t1"]))
        try feed(pane.session, backgroundChanged([]))
        uptime += 29
        ws.releaseUnplaced()
        XCTAssertNotNil(ws.panes[id])
        uptime += 2
        XCTAssertFalse(pane.session.isAwaitingBackgroundFollowUp)
        ws.releaseUnplaced()
        XCTAssertNil(ws.panes[id], "寬限期過了還沒開工，照一般規則收掉，不能永遠留著")
    }

    @MainActor
    func testTaggedUserNotificationAlsoStartsGrace() throws {
        let (ws, id, pane) = try makeUnplacedChat()
        try feed(pane.session, ["type": "user", "message": ["role": "user", "content": "<task-notification>done</task-notification>"]])
        ws.releaseUnplaced()
        XCTAssertNotNil(ws.panes[id])
    }

    @MainActor
    func testFinishedFollowUpTurnEndsGraceAtOnce() throws {
        let (ws, id, pane) = try makeUnplacedChat()
        try feed(pane.session, ["type": "system", "subtype": "task_notification", "task_id": "t1"])
        try feed(pane.session, ["type": "assistant"])
        XCTAssertFalse(pane.session.isAwaitingBackgroundFollowUp, "跟進回合開始就不用再等")
        try feed(pane.session, ["type": "result", "subtype": "success"])
        ws.releaseUnplaced()
        XCTAssertNil(ws.panes[id], "跟進回合做完就照一般規則收")
    }

    @MainActor
    func testNotificationDuringTurnStillCoversTheNextTurn() throws {
        let (_, _, pane) = try makeUnplacedChat()
        var uptime: TimeInterval = 1_000
        pane.session.uptimeProvider = { uptime }
        try feed(pane.session, ["type": "assistant"])
        try feed(pane.session, ["type": "system", "subtype": "task_notification", "task_id": "t1"])
        uptime += 300
        try feed(pane.session, ["type": "result", "subtype": "success"])
        XCTAssertTrue(pane.session.isAwaitingBackgroundFollowUp, "回合中途收到的通知，下一輪開始前還要保護")
    }

    @MainActor
    func testUnchangedAndAmbientListsDoNotRenewGrace() throws {
        let (_, _, pane) = try makeUnplacedChat()
        var uptime: TimeInterval = 1_000
        pane.session.uptimeProvider = { uptime }
        pane.session.backgroundFollowUpGrace = 30
        try feed(pane.session, backgroundChanged(["t1"]))
        try feed(pane.session, backgroundChanged([]))
        uptime += 31
        try feed(pane.session, backgroundChanged([]))
        XCTAssertFalse(pane.session.isAwaitingBackgroundFollowUp, "沒有變化")
        try feed(pane.session, ["type": "system", "subtype": "background_tasks_changed",
                                "tasks": [["task_id": "a1", "task_type": "local_bash", "ambient": true]]])
        try feed(pane.session, backgroundChanged([]))
        XCTAssertFalse(pane.session.isAwaitingBackgroundFollowUp, "ambient 不算")
    }

    @MainActor
    func testGraceExpiryRechecksReleaseByItself() throws {
        let (ws, id, pane) = try makeUnplacedChat()
        pane.session.backgroundFollowUpGrace = 0.05
        try feed(pane.session, backgroundChanged(["t1"]))
        try feed(pane.session, backgroundChanged([]))
        ws.releaseUnplaced()
        XCTAssertNotNil(ws.panes[id])
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertNil(ws.panes[id], "到期後自己重新檢查，不靠別的事件")
    }

    // MARK: - 2. 閒置時切「全部不問」

    private final class Sent { var requestID: String?; var modes: [String] = [] }

    private let launchFlagError = "Cannot set permission mode to bypassPermissions because the session was not launched with --dangerously-skip-permissions"

    /// 用一個自己開的 sleep 當 claude 程序，才看得出程序有沒有被關掉。
    @MainActor
    private func makeRunningPane() throws -> (pane: ChatPane, session: ChatSession, process: Process, sent: Sent) {
        _ = NSApplication.shared
        let dir = try makeTempDir()
        let session = ChatSession(claudeSession: UUID(), directory: dir.path)
        let pane = ChatPane(session: session, theme: theme())
        pane.jsEvaluatorForTest = { _ in }
        pane.persistOwnActivityHandler = { _, _ in }
        pane.conversationID = UUID()
        pane.applyPermissionMode("auto")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        session.attachProcessForTest(process)
        let sent = Sent()
        session.outgoingWriteForTest = { obj in
            if (obj["request"] as? [String: Any])?["subtype"] as? String == "set_permission_mode" {
                sent.requestID = obj["request_id"] as? String
                sent.modes.append((obj["request"] as? [String: Any])?["mode"] as? String ?? "")
            }
            return true
        }
        let id = pane.conversationID!
        addTeardownBlock { @MainActor in
            SessionActivity.shared.clear(id)
            if process.isRunning { process.terminate() }
        }
        return (pane, session, process, sent)
    }

    @MainActor
    private func refuse(_ session: ChatSession, _ sent: Sent, error: String? = nil) throws {
        let id = try XCTUnwrap(sent.requestID, "應送出 set_permission_mode")
        try feed(session, ["type": "control_response",
                           "response": ["subtype": "error", "request_id": id, "error": error ?? launchFlagError]])
    }

    @MainActor
    func testIdleConfirmedBypassRestartsWithThatMode() throws {
        let (pane, session, process, sent) = try makeRunningPane()
        var stored: [String?] = []
        var errors: [String] = []
        pane.onPermissionModeChange = { stored.append($0) }
        let forward = session.onPermissionModeError
        session.onPermissionModeError = { errors.append($0); forward?($0) }
        pane.skipPermissionConfirmationForTest()
        pane.testSetPermissionMode("bypassPermissions")
        try refuse(session, sent)

        XCTAssertEqual(session.permissionMode, "bypassPermissions", "下一則要用全部不問開")
        XCTAssertEqual(stored, ["bypassPermissions"], "要寫回聊天室設定")
        XCTAssertNil(session.pendingPermissionMode)
        XCTAssertTrue(errors.isEmpty, "不該只跳錯誤：\(errors)")
        process.waitUntilExitWithTimeout(5)
        XCTAssertFalse(process.isRunning, "舊程序要關掉")
    }

    /// 不該重開的情況：模式不變、程序還活著、有一則提示。
    @MainActor
    private func assertNoRestart(userConfirmed: Bool = true, error: String? = nil,
                                 _ prepare: (ChatPane, ChatSession) throws -> Void = { _, _ in },
                                 afterRequest: (ChatPane, ChatSession) throws -> Void = { _, _ in },
                                 file: StaticString = #filePath, line: UInt = #line) throws {
        let (pane, session, process, sent) = try makeRunningPane()
        try prepare(pane, session)
        var errors: [String] = []
        let forward = session.onPermissionModeError
        session.onPermissionModeError = { errors.append($0); forward?($0) }
        if userConfirmed {
            pane.skipPermissionConfirmationForTest()
            pane.testSetPermissionMode("bypassPermissions")
        } else {
            session.setPermissionMode("bypassPermissions")
        }
        try afterRequest(pane, session)
        try refuse(session, sent, error: error)
        XCTAssertNotEqual(session.permissionMode, "bypassPermissions", file: file, line: line)
        XCTAssertNil(session.pendingPermissionMode, file: file, line: line)
        XCTAssertTrue(process.isRunning, "程序不能被關掉", file: file, line: line)
        XCTAssertEqual(errors.count, 1, "要有一則提示", file: file, line: line)
    }

    @MainActor
    func testUnconfirmedRequestNeverRestarts() throws {
        try assertNoRestart(userConfirmed: false)
    }

    @MainActor
    func testOtherErrorDoesNotRestart() throws {
        try assertNoRestart(error: "Cannot set permission mode to bypassPermissions because it is disabled by settings")
    }

    @MainActor
    func testWorkingChatOnlyGetsHint() throws {
        try assertNoRestart { _, session in try self.feed(session, ["type": "assistant"]) }
    }

    @MainActor
    func testBackgroundWorkBlocksRestart() throws {
        try assertNoRestart { pane, _ in
            SessionActivity.shared.observe(self.backgroundChanged(["t1"]), conversation: pane.conversationID, directory: nil)
        }
    }

    @MainActor
    func testJustFinishedBackgroundBlocksRestart() throws {
        try assertNoRestart { _, session in
            try self.feed(session, self.backgroundChanged(["t1"]))
            try self.feed(session, self.backgroundChanged([]))
        }
    }

    @MainActor
    func testQueuedMessageBlocksRestart() throws {
        try assertNoRestart(afterRequest: { _, session in
            session.isRunningForTest = true   // 沒有真的 stdin，讓 send 走測試寫入口
            XCTAssertTrue(session.send(text: "排隊的下一則", images: [], uuid: UUID().uuidString.lowercased()))
            XCTAssertTrue(session.hasUnacknowledgedInput)
        })
    }

    @MainActor
    func testExtraAccountNeverGetsBypass() throws {
        let (pane, session, process, sent) = try makeRunningPane()
        session.claudeAccountID = UUID()
        pane.skipPermissionConfirmationForTest()
        pane.testSetPermissionMode("bypassPermissions")
        XCTAssertNil(sent.requestID)
        XCTAssertEqual(session.permissionMode, "auto")
        XCTAssertTrue(process.isRunning)
    }

    @MainActor
    func testTighterModeReportedWhileWaitingWins() throws {
        try assertNoRestart(afterRequest: { _, session in
            try self.feed(session, ["type": "system", "subtype": "status", "permissionMode": "plan"])
        })
    }

    private func modeReport(_ mode: String) -> [String: Any] {
        ["type": "system", "subtype": "status", "permissionMode": mode]
    }

    @MainActor
    func testUnknownCurrentModeNeverRestarts() throws {
        try assertNoRestart { _, session in
            try self.feed(session, self.modeReport("dontAsk"))
            XCTAssertEqual(session.permissionMode, "dontAsk")
        }
    }

    @MainActor
    func testTighteningFromUnknownModeIsApplied() throws {
        let (pane, session, process, sent) = try makeRunningPane()
        try feed(session, modeReport("dontAsk"))
        pane.skipPermissionConfirmationForTest()
        pane.testSetPermissionMode("bypassPermissions")
        try feed(session, modeReport("plan"))
        XCTAssertEqual(session.permissionMode, "plan", "等待期間的收緊要生效")
        try refuse(session, sent)
        XCTAssertEqual(session.permissionMode, "plan")
        XCTAssertTrue(process.isRunning)
    }

    @MainActor
    func testUnrankedTighteningWhileWaitingWins() throws {
        try assertNoRestart(afterRequest: { _, session in
            try self.feed(session, self.modeReport("dontAsk"))
        })
    }

    @MainActor
    func testShiftTabOffersBypassAgainAfterBusyRefusal() throws {
        let (pane, session, _, sent) = try makeRunningPane()
        pane.skipPermissionConfirmationForTest()
        try feed(session, ["type": "assistant"])
        pane.testSetPermissionMode("bypassPermissions")
        try refuse(session, sent)
        XCTAssertEqual(session.nextPermissionMode(after: "auto"), "default", "還在忙時 ⇧ Tab 可以繞過去")
        try feed(session, ["type": "result", "subtype": "success"])
        pane.cycleMode()
        XCTAssertEqual(sent.modes, ["bypassPermissions", "bypassPermissions"], "閒下來要能再用 ⇧ Tab 切一次")
    }

    @MainActor
    func testEngineChangeRequiresNewConfirmation() throws {
        let (pane, session, _, sent) = try makeRunningPane()
        var asked: [String] = []
        pane.askBypassConfirmation = { asked.append($0); return false }
        pane.applyModel("local:apple:test")
        pane.skipPermissionConfirmationForTest()   // 在別的引擎確認過
        pane.applyModel(nil)
        session.isRunningForTest = true
        pane.testSetPermissionMode("bypassPermissions")
        XCTAssertEqual(asked, ["Claude"], "Claude 要自己確認一次")
        XCTAssertTrue(sent.modes.isEmpty)
    }

    @MainActor
    func testNewConversationRequiresNewConfirmation() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir()
        let session = ChatSession(claudeSession: UUID(), directory: dir.path)
        let pane = ChatPane(session: session, theme: theme())
        pane.jsEvaluatorForTest = { _ in }
        var asked = 0
        pane.askBypassConfirmation = { _ in asked += 1; return true }
        pane.testSetPermissionMode("bypassPermissions")
        pane.testSetPermissionMode("bypassPermissions")
        XCTAssertEqual(asked, 1, "同一段確認一次就好")
        session.forkFrom = session.claudeSession   // 「在這裡接手（複製一份）」做的事：換成新對話
        pane.testSetPermissionMode("bypassPermissions")
        XCTAssertEqual(asked, 2, "新對話要重新確認")
    }

    @MainActor
    func testOwnRetiringProcessIsNotLiveElsewhere() throws {
        let (pane, session, process, sent) = try makeRunningPane()
        let pid = process.processIdentifier
        let conversation = session.claudeSession
        pane.liveSessionsProvider = { [conversation: LiveSession(pid: pid, tmux: "", kind: "interactive")] }
        pane.skipPermissionConfirmationForTest()
        pane.testSetPermissionMode("bypassPermissions")
        try refuse(session, sent)
        XCTAssertNil(pane.liveElsewhere(), "剛被自己關掉、登記檔還在的舊程序不算別處")
        let other = getpid()
        pane.liveSessionsProvider = { [conversation: LiveSession(pid: other, tmux: "", kind: "interactive")] }
        XCTAssertNotNil(pane.liveElsewhere(), "別人的程序照樣要擋")
    }

    // MARK: - 換引擎／新對話不沿用「全部不問」

    private final class Modes { var stored: [String?] = []; var asked = 0; var answer = true }

    /// 沒有在跑的格子：確認後模式直接生效。
    @MainActor
    private func makeIdlePane() throws -> (pane: ChatPane, session: ChatSession, modes: Modes) {
        _ = NSApplication.shared
        let dir = try makeTempDir()
        let session = ChatSession(claudeSession: UUID(), directory: dir.path)
        let pane = ChatPane(session: session, theme: theme())
        pane.jsEvaluatorForTest = { _ in }
        pane.persistOwnActivityHandler = { _, _ in }
        let modes = Modes()
        pane.askBypassConfirmation = { _ in modes.asked += 1; return modes.answer }
        pane.onPermissionModeChange = { modes.stored.append($0) }
        return (pane, session, modes)
    }

    @MainActor
    private func enterBypass(_ pane: ChatPane, _ session: ChatSession) {
        pane.testSetPermissionMode("bypassPermissions")
        XCTAssertEqual(session.permissionMode, "bypassPermissions")
    }

    @MainActor
    func testEngineChangeDropsAppliedBypass() throws {
        let (pane, session, modes) = try makeIdlePane()
        pane.applyModel("local:apple:test")
        enterBypass(pane, session)
        pane.applyModel(nil)
        XCTAssertEqual(session.permissionMode, "default")
        XCTAssertEqual(modes.stored.last, "default", "要寫回聊天室設定")
    }

    @MainActor
    func testMlxToLocalEndpointDropsBypass() throws {
        let saved = appDefaults.data(forKey: "localModels")
        addTeardownBlock { appDefaults.set(saved, forKey: "localModels") }
        let local = LocalModel(name: "測試端點", baseURL: "http://127.0.0.1:1", model: "test")
        LocalModel.all = [local]
        let (pane, session, modes) = try makeIdlePane()
        pane.applyModel("local:mlx:test")
        enterBypass(pane, session)
        pane.applyModel("local:" + local.id.uuidString)
        XCTAssertNotNil(session.localEndpoint)
        XCTAssertEqual(session.permissionMode, "default")
        modes.answer = false
        pane.testSetPermissionMode("bypassPermissions")
        XCTAssertEqual(modes.asked, 2, "顯示名相同的兩種本機引擎也要重新確認")
        XCTAssertEqual(session.permissionMode, "default")
    }

    @MainActor
    func testSameEngineModelChangeKeepsBypass() throws {
        let (pane, session, _) = try makeIdlePane()
        pane.applyModel("opus")
        enterBypass(pane, session)
        pane.applyModel("sonnet")
        XCTAssertEqual(session.permissionMode, "bypassPermissions", "同一個引擎換模型不動權限")
    }

    @MainActor
    func testTakeOverDropsBypass() throws {
        let (pane, session, modes) = try makeIdlePane()
        enterBypass(pane, session)
        pane.takeOver()
        XCTAssertEqual(session.permissionMode, "default")
        XCTAssertEqual(modes.stored.last, "default")
        modes.answer = false
        pane.testSetPermissionMode("bypassPermissions")
        XCTAssertEqual(session.permissionMode, "default", "新對話按取消就維持 default")
    }

    @MainActor
    func testStoreOnlyEngineChangeDropsBypass() throws {
        let dir = try makeTempDir()
        let store = Store(directory: dir)
        let project = store.addProject(path: dir.path)
        let id = store.createConversation(in: project.id).id
        let index = try XCTUnwrap(store.conversations.firstIndex { $0.id == id })
        store.conversations[index].model = "local:mlx:test"
        store.conversations[index].permissionMode = "bypassPermissions"
        store.storeModel(id, model: "sonnet", effort: nil)
        XCTAssertEqual(store.conversation(id)?.permissionMode, "default")

        store.conversations[index].permissionMode = "bypassPermissions"
        store.storeModel(id, model: "opus", effort: nil)
        XCTAssertEqual(store.conversation(id)?.permissionMode, "bypassPermissions", "Claude 之間換模型不動")
    }

    @MainActor
    func testRefusedExtraAccountDoesNotRememberConfirmation() throws {
        let (pane, session, modes) = try makeIdlePane()
        session.claudeAccountID = UUID()
        pane.testSetPermissionMode("bypassPermissions")
        session.claudeAccountID = nil
        pane.testSetPermissionMode("bypassPermissions")
        XCTAssertEqual(modes.asked, 2)
    }

    @MainActor
    func testQueuedTighteningDoesNotLockOutShiftTab() throws {
        let (pane, session, _, sent) = try makeRunningPane()
        pane.skipPermissionConfirmationForTest()
        pane.testSetPermissionMode("bypassPermissions")
        session.setPermissionMode("default")   // 回覆前又按了一下，排在後面
        try refuse(session, sent)
        let queued = try XCTUnwrap(sent.requestID)
        try feed(session, ["type": "control_response", "response": ["subtype": "success", "request_id": queued]])
        XCTAssertEqual(session.permissionMode, "default")
        XCTAssertEqual(session.nextPermissionMode(after: "auto"), "bypassPermissions")
    }

    // MARK: - 3. 背景指令進度條

    private func shellItem(_ command: String, timeout: TimeInterval?) -> RunningItem {
        RunningItem(id: "x", text: command, since: Date(), background: true, kind: "bash",
                    command: command, timeoutSeconds: timeout)
    }

    private func observedItem(_ command: String, timeout: Int?) throws -> RunningItem {
        let activity = SessionActivity.shared
        let id = UUID()
        addTeardownBlock { activity.clear(id) }
        var input: [String: Any] = ["command": command, "description": "工作", "run_in_background": true]
        if let timeout { input["timeout"] = timeout }
        activity.observe(["type": "assistant", "message": ["content": [
            ["type": "tool_use", "id": "tu", "name": "Bash", "input": input]]]], conversation: id, directory: nil)
        activity.observe(backgroundChanged(["t1"]).merging(["tasks": [["task_id": "t1", "task_type": "local_bash", "description": "工作"]]]) { _, b in b },
                         conversation: id, directory: nil)
        // 清單再送一次：有沒有明確上限的判斷要保持
        activity.observe(["type": "system", "subtype": "background_tasks_changed",
                          "tasks": [["task_id": "t1", "task_type": "local_bash", "description": "工作"]]],
                         conversation: id, directory: nil)
        return try XCTUnwrap(activity.running(id).first)
    }

    func testBarOnlyWithExplicitTimeout() throws {
        XCTAssertFalse(BackgroundShellProgress.showsBar(for: try observedItem("python3 aiStarter_mac.py -v", timeout: nil)))
        XCTAssertFalse(BackgroundShellProgress.showsBar(for: try observedItem("swift build", timeout: nil)))
        XCTAssertTrue(BackgroundShellProgress.showsBar(for: try observedItem("swift build", timeout: 600_000)))
        XCTAssertFalse(BackgroundShellProgress.showsBar(for: shellItem("make all", timeout: nil)), "掃到的程序沒有對到上限")
    }

    func testMentioningPetProgressDoesNotAddBar() throws {
        let command = "pet-progress start a --eta 30m --label x; python3 run.py; pet-progress done a"
        XCTAssertFalse(BackgroundShellProgress.showsBar(for: try observedItem(command, timeout: nil)))
        XCTAssertFalse(BackgroundShellProgress.showsBar(for: try observedItem("grep pet-progress src", timeout: nil)))
        XCTAssertTrue(BackgroundShellProgress.showsBar(for: try observedItem(command, timeout: 600_000)))
    }

    func testServerCommandsNeverShowBar() throws {
        let servers = [
            "python3 -m http.server 8000", "cd web && npm run dev", "pnpm dev", "yarn start", "npx vite --port 5173",
            "vite", "node /p/node_modules/.bin/vite preview", "./build/bin/llama-server -m m.gguf > log 2>&1",
            "tail -f app.log | grep ERROR", "tail -n 20 -F app.log", "uvicorn app:app", "uv run uvicorn app:app",
            ".venv/bin/python -m uvicorn app:app --port 18610", "python3 manage.py runserver", "python3 -u server.py",
            "PORT=3000 nohup node server.js", "/usr/bin/python3 -m mlx_lm.server --model m",
            "/opt/homebrew/Cellar/python/Python.app/Contents/MacOS/Python -m http.server", "flask run", "ollama serve"
        ]
        for command in servers {
            XCTAssertFalse(BackgroundShellProgress.showsBar(for: try observedItem(command, timeout: 600_000)), command)
        }
    }

    func testOrdinaryCommandsKeepBar() throws {
        let ordinary = [
            "swift build", "npm run build", "npm install", "npx vite build", "tail -n 50 app.log",
            "grep -r vite src", "kill $(cat llama-server.pid)", "timeout 60 tail -f app.log",
            "python3 -m pytest tests", "python3 test_server.py", "ollama pull qwen", "codex exec 'run the server'",
            "git commit -m 'start dev server'"
        ]
        for command in ordinary {
            XCTAssertTrue(BackgroundShellProgress.showsBar(for: try observedItem(command, timeout: 600_000)), command)
        }
    }
}

private extension Process {
    func waitUntilExitWithTimeout(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while isRunning && Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }
}

@MainActor
final class DeletedEndpointPermissionTests: XCTestCase {
    func testDeletedLocalEndpointDoesNotKeepBypass() {
        let f = Workspace.restoredPermissionMode
        XCTAssertEqual(f("local:GONE", "bypassPermissions", ["A"]), "default")
        XCTAssertEqual(f("local:A", "bypassPermissions", ["A"]), "bypassPermissions")
        XCTAssertEqual(f("local:mlx:x", "bypassPermissions", []), "bypassPermissions")
        XCTAssertEqual(f("opus", "bypassPermissions", []), "bypassPermissions")
        XCTAssertEqual(f("local:GONE", "plan", []), "plan")
    }
}

