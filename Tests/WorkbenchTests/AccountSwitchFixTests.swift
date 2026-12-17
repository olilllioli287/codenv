import AppKit
import XCTest
@testable import Workbench

/// 12/16 多帳號切帳審查的重現。會碰帳號目錄的案例要帶隔離參數（--state-dir、--claude-accounts-dir、--chat-claude 假 CLI），沒帶就跳過。
final class AccountSwitchFixTests: XCTestCase {
    private func limitEvent(_ text: String) -> [String: Any] {
        ["type": "assistant", "isApiErrorMessage": true, "error": "rate_limit", "apiErrorStatus": 429,
         "message": ["model": "<synthetic>", "content": [["type": "text", "text": text]]]]
    }

    private func wait(_ done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(8)
        while !done() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
        return done()
    }

    private func isolated() throws -> URL {
        guard let state = ClaudeTestRoots.state, ChatSession.testClaude != nil else {
            throw XCTSkip("需用隔離參數傳入 --state-dir 及假 CLI")
        }
        try ClaudeTestRoots.preflight()
        return state.appendingPathComponent(UUID().uuidString)
    }

    private struct Fixture {
        let dir: URL
        let store: Store
        let workspace: Workspace
        let account: ClaudeAccount
        var manager: ClaudeAccountManager { store.claudeAccountManager }
        var root: URL { URL(fileURLWithPath: account.configDirectory) }
    }

    /// 一個專案、一個已準備好假登入與假用量的額外帳號。change 在建立 Workspace 前改對話。
    private func fixture(_ change: (inout Conversation, ClaudeAccount) -> Void = { _, _ in }) throws -> Fixture {
        let dir = try isolated()
        let store = Store(directory: dir)
        let project = Project(name: "test", path: dir.path)
        store.projects = [project]
        var c = Conversation(projectID: project.id, title: "test")
        c.permissionMode = "default"
        let account = try ClaudeEnvironment.create(name: "backup")
        let root = URL(fileURLWithPath: account.configDirectory)
        try Data().write(to: root.appendingPathComponent("ready"))
        try Data("Current session: 0% used\nCurrent week (all models): 0% used\n".utf8)
            .write(to: root.appendingPathComponent("usage-output"))
        change(&c, account)
        store.conversations = [c]
        store.claudeAccounts = [account]
        XCTAssertTrue(store.saveNow())
        let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let theme = Theme(font: font, boldFont: font, lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark)
        return Fixture(dir: dir, store: store, workspace: Workspace(store: store, theme: theme), account: account)
    }

    private func loggedIn(_ f: Fixture, _ cwd: String) -> Bool {
        (try? f.manager.checked(f.account.id, cwd: cwd, probe: true, requireLogin: true)) != nil
    }

    private func touch(_ url: URL) throws { try Data().write(to: url) }

    /// 有自己設定檔（指紋和帳號根不同）的專案資料夾。
    private func project(_ f: Fixture, _ name: String) throws -> String {
        let folder = f.dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try Data("{\"outputStyle\":\"\(name)\"}".utf8).write(to: folder.appendingPathComponent(".claude/settings.json"))
        return folder.path
    }

    private func pump(_ seconds: TimeInterval = 0.5) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    /// 讓下一次 auth status 記下目前登入狀態後卡住。
    private func holdNextProbe(_ f: Fixture, _ start: () -> Void) throws {
        try touch(f.root.appendingPathComponent("hold"))
        start()
        XCTAssertTrue(wait { FileManager.default.fileExists(atPath: f.root.appendingPathComponent("holding").path) })
    }

    // 審查 1：recheck 之前發出的探測不能寫回。
    func testRecheckDiscardsProbeStartedBeforeLogout() throws {
        let f = try fixture()
        XCTAssertTrue(wait { loggedIn(f, f.account.configDirectory) })
        try holdNextProbe(f) { XCTAssertNil(f.manager.recheck(id: f.account.id)) }
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("ready"))
        XCTAssertNil(f.manager.recheck(id: f.account.id))
        pump()
        try touch(f.root.appendingPathComponent("release"))
        pump()
        XCTAssertEqual(f.manager.rows.first?.status, "未登入")
        XCTAssertFalse(loggedIn(f, f.account.configDirectory))
    }

    // 審查 1：舊探測是另一個指紋時，recheck 同樣要作廢它。
    func testRecheckDiscardsProbeFromAnotherProject() throws {
        let f = try fixture()
        XCTAssertTrue(wait { loggedIn(f, f.account.configDirectory) })
        let a = try project(f, "a")
        try holdNextProbe(f) { XCTAssertFalse(loggedIn(f, a)) }
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("ready"))
        XCTAssertNil(f.manager.recheck(id: f.account.id))
        pump()
        try touch(f.root.appendingPathComponent("release"))
        pump()
        XCTAssertEqual(f.manager.rows.first?.status, "未登入")
        XCTAssertFalse(loggedIn(f, a))
    }

    // 審查 2：登入方式不符是帳號層級失敗，其他指紋的快取也要作廢。
    func testUnsupportedLoginInvalidatesEveryFingerprint() throws {
        let f = try fixture()
        let a = try project(f, "a"), b = try project(f, "b")
        XCTAssertTrue(wait { loggedIn(f, f.account.configDirectory) })
        XCTAssertTrue(wait { loggedIn(f, a) })
        try touch(f.root.appendingPathComponent("alternate"))
        XCTAssertFalse(loggedIn(f, b))
        XCTAssertTrue(wait { f.manager.rows.first?.blockedReason == "僅支援 Claude.ai 訂閱" })
        XCTAssertFalse(loggedIn(f, a))
    }

    // 審查 2 的另一條路：手動切換時查到未登入，也要作廢快取。
    func testFailedManualSwitchCheckInvalidatesCache() throws {
        let f = try fixture()
        XCTAssertTrue(wait { loggedIn(f, f.account.configDirectory) })
        XCTAssertTrue(wait { loggedIn(f, f.dir.path) })
        let pane = try XCTUnwrap(f.workspace.pane(for: f.store.conversations[0]) as? ChatPane)
        defer { pane.session.terminate() }
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("ready"))
        var message: String?
        pane.switchClaudeHistory(to: f.account.id, confirm: { _ in true }) { message = $0 ?? "" }
        XCTAssertTrue(wait { message != nil })
        XCTAssertEqual(message, "請先登入目標帳號")
        XCTAssertFalse(loggedIn(f, f.dir.path))
    }

    // 審查 3：在別處登入後，其他指紋的「未登入」不能繼續擋著。
    func testLoginSeenByProjectClearsStaleLoggedOutEntries() throws {
        let f = try fixture { _, account in
            try? FileManager.default.removeItem(atPath: account.configDirectory + "/ready")
        }
        XCTAssertTrue(wait { f.manager.rows.first?.status == "未登入" })
        try touch(f.root.appendingPathComponent("ready"))
        let a = try project(f, "a")
        let env = try f.manager.transferEnvironment(f.account.id, cwd: a)
        try f.manager.acceptTransferProbe(f.account.id, env: env)
        XCTAssertTrue(wait { ClaudeAccountUsage.shared.snapshot(for: f.account.id).readAt != nil }, "登入後要查得到用量")
        XCTAssertTrue(wait { loggedIn(f, f.account.configDirectory) })
    }

    /// 從預設帳號的聊天室手動切到額外帳號；message 在回呼前是 nil，成功是空字串。
    private func switchToAccount(_ f: Fixture, _ pane: ChatPane, _ done: @escaping (String) -> Void) {
        pane.switchClaudeHistory(to: f.account.id, confirm: { _ in true }) { done($0 ?? "") }
    }

    // 複驗 1：recheck 之前發起的手動切換查詢，回來後不能寫快取。
    func testManualSwitchStartedBeforeRecheckIsDiscarded() throws {
        let f = try fixture()
        XCTAssertTrue(wait { loggedIn(f, f.account.configDirectory) })
        let id = f.store.conversations[0].id
        let history = try f.store.accountTranscript(f.store.conversations[0])
        try FileManager.default.createDirectory(at: history.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: history)
        let pane = try XCTUnwrap(f.workspace.pane(for: f.store.conversations[0]) as? ChatPane)
        defer { pane.session.terminate() }
        var message: String?
        try holdNextProbe(f) { switchToAccount(f, pane) { message = $0 } }
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("ready"))
        XCTAssertNil(f.manager.recheck(id: f.account.id))
        XCTAssertTrue(wait { f.manager.rows.first?.status == "未登入" })
        try touch(f.root.appendingPathComponent("release"))
        XCTAssertTrue(wait { message != nil })
        XCTAssertNotEqual(message, "")
        XCTAssertNil(f.store.conversation(id)?.claudeAccountID)
        XCTAssertFalse(loggedIn(f, f.dir.path))
    }

    // 複驗 1 反向：舊的「未登入」晚到，不能洗掉重新檢查後的登入快取。
    func testStaleManualSwitchDoesNotClearNewerLogin() throws {
        let f = try fixture()
        XCTAssertTrue(wait { loggedIn(f, f.account.configDirectory) })
        let pane = try XCTUnwrap(f.workspace.pane(for: f.store.conversations[0]) as? ChatPane)
        defer { pane.session.terminate() }
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("ready"))
        var message: String?
        try holdNextProbe(f) { switchToAccount(f, pane) { message = $0 } }
        try touch(f.root.appendingPathComponent("ready"))
        XCTAssertNil(f.manager.recheck(id: f.account.id))
        XCTAssertTrue(wait { f.manager.rows.first?.status == "已登入" })
        try touch(f.root.appendingPathComponent("release"))
        XCTAssertTrue(wait { message != nil })
        XCTAssertTrue(loggedIn(f, f.account.configDirectory))
        XCTAssertEqual(f.manager.rows.first?.status, "已登入")
    }

    // 複驗 2：查到未登入、同時那個專案的設定又變了，其他指紋一樣要作廢。
    func testLoggedOutProbeWithChangedSettingsInvalidatesEveryFingerprint() throws {
        let f = try fixture()
        let a = try project(f, "a"), b = try project(f, "b")
        XCTAssertTrue(wait { loggedIn(f, f.account.configDirectory) })
        XCTAssertTrue(wait { loggedIn(f, a) })
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("ready"))
        try holdNextProbe(f) { XCTAssertFalse(loggedIn(f, b)) }
        try Data("{\"outputStyle\":\"changed\"}".utf8).write(to: URL(fileURLWithPath: b + "/.claude/settings.json"))
        try touch(f.root.appendingPathComponent("release"))
        XCTAssertTrue(wait { f.manager.rows.first?.blockedReason == "查詢期間設定已變更，請重新檢查" })
        XCTAssertFalse(loggedIn(f, a))
    }

    // 複驗 3：手動切換查到帳號根不符，要和探測一樣停用帳號。
    func testManualSwitchRootMismatchDisablesAccount() throws {
        let f = try fixture()
        XCTAssertTrue(wait { loggedIn(f, f.account.configDirectory) })
        let pane = try XCTUnwrap(f.workspace.pane(for: f.store.conversations[0]) as? ChatPane)
        defer { pane.session.terminate() }
        try touch(f.root.appendingPathComponent("wrong"))
        var message: String?
        switchToAccount(f, pane) { message = $0 }
        XCTAssertTrue(wait { message != nil })
        XCTAssertEqual(message, "Claude 回報的帳號目錄不符")
        XCTAssertEqual(f.store.claudeAccounts.first?.disabled, true)
        XCTAssertEqual(f.manager.rows.first?.status, "已停用")
        XCTAssertEqual(Store(directory: f.dir).claudeAccounts.first?.disabled, true)
    }

    // 1
    func testProbeCacheSurvivesOtherProjects() throws {
        let f = try fixture()
        let a = f.dir.appendingPathComponent("a"), b = f.dir.appendingPathComponent("b")
        for (folder, value) in [(a, "a"), (b, "b")] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(".claude"), withIntermediateDirectories: true)
            try Data("{\"outputStyle\":\"\(value)\"}".utf8).write(to: folder.appendingPathComponent(".claude/settings.json"))
        }
        XCTAssertTrue(wait { loggedIn(f, f.account.configDirectory) })
        XCTAssertTrue(wait { loggedIn(f, a.path) })
        XCTAssertTrue(loggedIn(f, f.account.configDirectory), "專案探測不能清掉帳號根（用量查詢）的快取")
        XCTAssertTrue(wait { loggedIn(f, f.account.configDirectory) })
        XCTAssertTrue(wait { loggedIn(f, b.path) })
        XCTAssertTrue(loggedIn(f, a.path), "另一個專案的探測不能清掉這個專案的快取")
    }

    // 2
    func testParseRejectsJustPassedResetInsteadOfNextYear() throws {
        let iso = ISO8601DateFormatter()
        let now = try XCTUnwrap(iso.date(from: "2026-12-17T07:00:05Z"))
        let stale = "Current session: 100% used · resets Dec 17 at 3pm (Asia/Taipei)"
        XCTAssertNil(ClaudeUsageWindow.parse(stale, now: now), "剛過重置的舊日期不能推成明年")
        let newYear = try XCTUnwrap(iso.date(from: "2026-12-31T00:00:00Z"))
        let next = ClaudeUsageWindow.parse("Current week (all models): 1% used · resets Jan 3 at 3pm (Asia/Taipei)", now: newYear)
        XCTAssertEqual(next?.first?.resetAt, iso.date(from: "2027-01-03T07:00:00Z"))
    }

    // 3
    func testResidualWakeRecordDoesNotBlockSwitch() throws {
        let f = try fixture()
        let id = f.store.conversations[0].id
        let wakes = QuotaWakeStore(fileURL: f.dir.appendingPathComponent("quota-wakes.json"))
        wakes.roleOf = { _ in .commander }
        f.workspace.quotaWakes = wakes
        _ = wakes.handleRateLimitEvent(limitEvent("You've hit your 5-hour limit · resets 11pm (UTC)"), for: id)
        XCTAssertNotNil(wakes.record(for: id)?.wakeAt)
        XCTAssertTrue(f.workspace.blocksAccountSwitch(id), "有效排程仍要擋")
        wakes.cancelScheduledWakeKeepingAttempts(for: id, reason: "test")
        XCTAssertNotNil(wakes.record(for: id))
        XCTAssertFalse(f.workspace.blocksAccountSwitch(id), "只剩次數紀錄不能擋")
        _ = wakes.handleRateLimitEvent(limitEvent("Weekly limit reached"), for: id)
        XCTAssertNotNil(wakes.record(for: id))
        XCTAssertFalse(f.workspace.blocksAccountSwitch(id), "每週提醒沒有排程，不能擋")
        f.workspace.hasScheduleOrHandoff = { _ in true }
        XCTAssertTrue(f.workspace.blocksAccountSwitch(id))
    }

    // 4a
    func testReturnWithoutResetTimeNeedsLaterReading() {
        let now = Date()
        var c = Conversation(projectID: UUID(), title: "fixture")
        let id = UUID()
        c.claudeAccountID = id
        c.maxTrip = MaxTrip(target: id, session: c.claudeSession, window: .weekly, left: now.addingTimeInterval(-3600), reset: nil)
        func usage(_ used: Int, readAt: Date) -> ClaudeUsageSnapshot {
            ClaudeUsageSnapshot(windows: ["session", "week (all models)"].map {
                ClaudeUsageWindow(name: $0, usedPercent: used, resetAt: now.addingTimeInterval(3600), sourceTimeZone: nil)
            }, readAt: readAt, error: nil, isLoading: false, isStale: false)
        }
        XCTAssertTrue(c.canReturn(now, usage: usage(3, readAt: now), overBudget: false))
        XCTAssertFalse(c.canReturn(now, usage: usage(100, readAt: now), overBudget: false))
        XCTAssertFalse(c.canReturn(now, usage: usage(99, readAt: now), overBudget: false), "沒有重置時間時要剩 25% 以上")
        XCTAssertFalse(c.canReturn(now, usage: usage(76, readAt: now), overBudget: false))
        XCTAssertTrue(c.canReturn(now, usage: usage(75, readAt: now), overBudget: false))
        c.maxTrip = MaxTrip(target: id, session: c.claudeSession, window: .weekly, left: now.addingTimeInterval(-1800), reset: nil)
        XCTAssertFalse(c.canReturn(now, usage: usage(3, readAt: now.addingTimeInterval(-60)), overBudget: false),
                       "切出未滿半小時時取得的讀數不算恢復")
    }

    // 4b
    func testLegacyWeeklyStaysOnAfterSwitchingOut() {
        var c = Conversation(projectID: UUID(), title: "fixture")
        let id = UUID()
        c.claudeFallbackID = id
        XCTAssertTrue(c.permits(.weekly))
        c.claudeAccountID = id
        c.claudeFallbackID = nil
        c.maxTrip = MaxTrip(target: id, session: c.claudeSession, window: .weekly, left: Date(), reset: nil)
        XCTAssertTrue(c.permits(.weekly), "隱式開啟的每週切帳在切出後仍要能走到切回")
        c.fallbackWeekly = false
        XCTAssertFalse(c.permits(.weekly))
    }

    // 5
    func testChangedSettingsDoesNotKillRunningTurn() throws {
        let f = try fixture { $0.claudeAccountID = $1.id }
        let c = f.store.conversations[0]
        let chat = ChatSession(claudeSession: c.claudeSession, directory: f.dir.path)
        chat.accountStore = f.store
        chat.accountConversationID = c.id
        chat.claudeAccountID = f.account.id
        chat.permissionMode = "default"
        defer { chat.terminate() }
        func send(_ text: String) -> Bool { chat.send(text: text, images: [], uuid: UUID().uuidString) }
        XCTAssertTrue(wait { loggedIn(f, f.dir.path) })
        XCTAssertTrue(send("hold-for-keyboard"))
        XCTAssertTrue(wait { !chat.hasUnacknowledgedInput })
        XCTAssertEqual(chat.status, .working)
        try FileManager.default.createDirectory(at: f.dir.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: f.dir.appendingPathComponent(".claude/settings.local.json"))
        XCTAssertFalse(send("interject"))
        XCTAssertTrue(wait { loggedIn(f, f.dir.path) })
        XCTAssertFalse(send("interject"), "設定變了要拒絕插話")
        XCTAssertTrue(chat.isRunning, "拒絕插話不能結束進行中的工作")
        XCTAssertEqual(chat.status, .working)
    }

    // 6a
    func testHistoryAndCopyWithoutProjectsFolder() throws {
        let dir = try isolated()
        let root = dir.appendingPathComponent("fresh-home")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let env = ClaudeEnvironment(root: root.path, cwd: dir.path, fingerprint: Data(), executable: "/usr/bin/false")
        let session = UUID()
        XCTAssertEqual(try env.hasHistory(session), false)
        let source = dir.appendingPathComponent("source.jsonl")
        try Data("{}\n".utf8).write(to: source)
        let target = env.transcript(session)
        try ClaudeEnvironment.checkTransferTarget(target)
        try ClaudeEnvironment.copyForFallback(from: source, to: target, backupExisting: true) { true }
        XCTAssertEqual(try Data(contentsOf: target), Data("{}\n".utf8))
        XCTAssertEqual(try env.hasHistory(session), true)
    }

    // 6b
    func testTransferProbeKeepsUsageRegistration() throws {
        let f = try fixture()
        // Workspace 建立時的啟動探測還在背景，主佇列尚未收到結果。
        let env = try f.manager.transferEnvironment(f.account.id, cwd: f.dir.path)
        try f.manager.acceptTransferProbe(f.account.id, env: env)
        XCTAssertTrue(wait { ClaudeAccountUsage.shared.snapshot(for: f.account.id).readAt != nil }, "手動切入後要查得到用量")
        XCTAssertEqual(f.manager.rows.first?.status, "已登入")
    }

    // 7
    func testContinueKeepsButtonWhenSendFails() throws {
        // 歷史遺失：登入檢查會過，但啟動前核對會拒絕送出。
        let f = try fixture {
            $0.claudeAccountID = $1.id
            $0.claudeHistoryExpected = true
            $0.claudeAwaitingResume = $0.claudeSession
        }
        let c = f.store.conversations[0]
        let pane = try XCTUnwrap(f.workspace.pane(for: c) as? ChatPane)
        defer { pane.session.terminate() }
        XCTAssertNotNil(pane.fallbackButton)
        XCTAssertTrue(wait { loggedIn(f, pane.session.directory) })
        pane.continueFallback()
        XCTAssertNotNil(pane.fallbackButton, "沒送出去要能再按一次")
        XCTAssertEqual(f.store.conversation(c.id)?.claudeAwaitingResume, c.claudeSession)
        XCTAssertEqual(Store(directory: f.dir).conversation(c.id)?.claudeAwaitingResume, c.claudeSession)
        XCTAssertEqual(try OutboxPersistence(directory: f.dir, conversationID: c.id).read().count, 0)
    }

    // 9a
    func testFableWeeklyLimitIsNotAccountLimit() {
        XCTAssertFalse(QuotaLimitParser.isAccountWeeklyLimit(limitEvent("You've hit your Fable weekly limit")))
        XCTAssertTrue(QuotaLimitParser.isAccountWeeklyLimit(limitEvent("You've hit your weekly limit")))
    }

    // 9b：這一條要在只帶 --state-dir、不帶 --claude-home 的情況下跑才有意義。
    func testChildEnvironmentUsesTestClaudeHome() throws {
        _ = try isolated()
        let home = try XCTUnwrap(ClaudeTestRoots.home)
        XCTAssertTrue(Workspace.environment().contains("CLAUDE_CONFIG_DIR=" + home))
    }
}
