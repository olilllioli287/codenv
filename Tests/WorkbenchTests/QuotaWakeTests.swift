import AppKit
import Darwin
import Foundation
import XCTest
@testable import Workbench

final class QuotaWakeTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var loggedEvents: [(String, String)] = []
    private let logLock = NSLock()

    override func setUp() {
        super.setUp()
        logLock.lock()
        loggedEvents = []
        logLock.unlock()
        EventLog.testSink = { [weak self] cat, msg in
            guard let self else { return }
            self.logLock.lock()
            self.loggedEvents.append((cat, msg))
            self.logLock.unlock()
        }
    }

    override func tearDown() {
        EventLog.testSink = nil
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(prefix: String = "quotawake-test") throws -> URL {
        let base = URL(fileURLWithPath: "/private/tmp/claude-\(getuid())", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let dir = base.appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeDate(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int = 0, tz: TimeZone) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        return cal.date(from: DateComponents(calendar: cal, timeZone: tz, year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    private func makeRateLimitEvent(text: String, status: Any = 429, model: String = "<synthetic>", error: String = "rate_limit", isApiError: Bool = true) -> [String: Any] {
        [
            "type": "assistant",
            "isApiErrorMessage": isApiError,
            "error": error,
            "apiErrorStatus": status,
            "message": [
                "role": "assistant",
                "model": model,
                "content": [["type": "text", "text": text]],
            ],
        ]
    }

    private func readQuotaWakeFile(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return try XCTUnwrap(obj)
    }

    // MARK: - 1. 時間解析各格式與事件偵測

    func testFallbackRequiresConfirmedMainTurnQuotaAndResult() {
        let limit = makeRateLimitEvent(text: "You've hit your weekly limit")
        var child = limit
        child["parent_tool_use_id"] = "child"
        let error: [String: Any] = ["type": "result", "is_error": true]
        for (event, result, expected) in [
            (limit, error, 1),
            (child, error, 0),
            (makeRateLimitEvent(text: "Weekly limit (all models)"), error, 1),
            (makeRateLimitEvent(text: "Weekly limit for Opus"), error, 0),
            (makeRateLimitEvent(text: "Sonnet weekly limit"), error, 0),
            (makeRateLimitEvent(text: "Haiku 每週額度已用完"), error, 0),
            (makeRateLimitEvent(text: "5-hour limit · resets 9:00am (UTC)"), error, 0),
            (makeRateLimitEvent(text: "limit · resets Dec 18 at 9am (UTC)"), error, 0),
            (makeRateLimitEvent(text: "busy"), error, 0),
            (makeRateLimitEvent(text: "weekly limit", status: 503), error, 0),
            (limit, ["type": "result", "subtype": "interrupted"], 0)
        ] {
            let chat = ChatSession(claudeSession: UUID(), directory: NSTemporaryDirectory())
            var calls = 0
            chat.onQuotaResult = { calls += 1 }
            chat.processClaudeEvent(line: "", event: event)
            XCTAssertEqual(calls, 0)
            chat.processClaudeEvent(line: "", event: result)
            XCTAssertEqual(calls, expected)
            chat.processClaudeEvent(line: "", event: error)
            XCTAssertEqual(calls, expected)
        }
    }

    func testFallbackNullParentClearsWeeklySignal() {
        let chat = ChatSession(claudeSession: UUID(), directory: NSTemporaryDirectory())
        chat.onQuotaResult = { XCTFail("一般主回合訊息應清除每週限額") }
        chat.processClaudeEvent(line: "", event: makeRateLimitEvent(text: "Weekly limit"))
        chat.processClaudeEvent(line: "", event: ["type": "assistant", "parent_tool_use_id": NSNull()])
        chat.processClaudeEvent(line: "", event: ["type": "result"])
    }

    func testFallbackFakeCLI() throws {
        guard let state = ClaudeTestRoots.state, ChatSession.testClaude != nil else {
            throw XCTSkip("需用隔離測試腳本傳入 --state-dir 及假 CLI")
        }
        try ClaudeTestRoots.preflight()
        let dir = state.appendingPathComponent(UUID().uuidString)
        let initial = Store(directory: dir)
        let project = Project(name: "test", path: dir.path)
        initial.projects = [project]
        var c = Conversation(projectID: project.id, title: "test")
        c.permissionMode = "default"
        initial.conversations = [c]
        let account = try ClaudeEnvironment.create(name: "backup")
        let root = URL(fileURLWithPath: account.configDirectory)
        try Data().write(to: root.appendingPathComponent("ready"))
        try Data("Current session: 0% used\nCurrent week (all models): 0% used\n".utf8)
            .write(to: root.appendingPathComponent("usage-output"))
        initial.claudeAccounts = [account]
        XCTAssertTrue(initial.saveNow())
        let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let theme = Theme(font: font, boldFont: font, lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark)
        let first = Workspace(store: initial, theme: theme)
        let firstPane = try XCTUnwrap(first.pane(for: c) as? ChatPane)
        XCTAssertNil(initial.conversation(c.id)?.claudeFallbackID)
        firstPane.setFallback(account.id)
        // 模擬 00.09.60 只保存備援 ID，後續每週限額事件必須真的切帳。
        initial.conversations[0].fallbackWeekly = nil
        initial.conversations[0].fallbackDaily = nil
        initial.conversations[0].fallbackFive = nil
        XCTAssertTrue(initial.saveNow())
        let store = Store(directory: dir)
        let saved = try XCTUnwrap(store.conversation(c.id))
        XCTAssertEqual(saved.claudeFallbackID, account.id)
        XCTAssertTrue(saved.permits(.weekly))
        XCTAssertFalse(saved.permits(.five))
        XCTAssertFalse(saved.permits(.daily))
        let workspace = Workspace(store: store, theme: theme)
        let pane = try XCTUnwrap(workspace.pane(for: saved) as? ChatPane)
        let chat = pane.session
        defer { chat.terminate() }
        func waitUntil(_ done: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(8)
            while !done() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
            return done()
        }
        let manager = store.claudeAccountManager
        XCTAssertTrue(waitUntil { (try? manager.checked(account.id, cwd: dir.path, probe: true, requireLogin: true)) != nil })
        XCTAssertTrue(waitUntil { !ClaudeAccountUsage.shared.snapshot(for: account.id).isStale })
        let inbox = OutboxPersistence(directory: dir, conversationID: c.id)
        let source = try store.accountTranscript(saved)
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: source)
        func hit() {
            chat.processClaudeEvent(line: "", event: makeRateLimitEvent(text: "Weekly limit"))
            chat.processClaudeEvent(line: "", event: ["type": "result", "is_error": true])
        }
        func blocked(_ reason: String) {
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            XCTAssertNil(store.conversation(c.id)?.claudeAccountID, reason)
            XCTAssertEqual(store.conversation(c.id)?.claudeFallbackID, account.id, reason)
        }
        func five(_ text: String = "5-hour limit · resets 9:00am (UTC)") {
            chat.processClaudeEvent(line: "", event: makeRateLimitEvent(text: text))
            chat.processClaudeEvent(line: "", event: ["type": "result", "is_error": true])
        }
        let budgetReset = Date().addingTimeInterval(90000)
        func budget(_ used: Int) {
            ClaudeAccountUsage.shared.beginDefault()([
                ClaudeUsageWindow(name: "week (all models)", usedPercent: used, resetAt: budgetReset, sourceTimeZone: nil),
                ClaudeUsageWindow(name: "session", usedPercent: 0, resetAt: nil, sourceTimeZone: nil)
            ])
        }
        budget(31)
        pane.setWindow(.daily, enabled: true)
        budget(42)
        pane.checkMaxQuota()
        blocked("今日增加 11 個百分點")
        budget(43)
        let budgetSnapshot = ClaudeAccountUsage.shared.snapshot(for: nil)
        XCTAssertEqual(UsageLog.weeklyIncrease(try XCTUnwrap(budgetSnapshot.window(.weekly)), now: Date()), 12)
        XCTAssertEqual(MaxWindow.dailyPoints, 12)
        pane.setWindow(.daily, enabled: false)
        ClaudeAccountUsage.shared.invalidate(nil)
        five(); blocked("五小時關閉")
        pane.setWindow(.five, enabled: true)
        XCTAssertTrue(Store(directory: dir).conversation(c.id)?.permits(.five) == true)
        five("Opus 5-hour limit"); blocked("單一模型")
        let wakeURL = dir.appendingPathComponent("quota-wakes.json")
        let wakes = QuotaWakeStore(fileURL: wakeURL)
        wakes.roleOf = { _ in .commander }
        workspace.onRateLimitEvent = { id, event in
            wakes.handleRateLimitEvent(event, for: id)
        }
        manager.scheduled = { wakes.record(for: $0) != nil }
        hit(); blocked("未啟用備援判斷時，每週提醒紀錄會阻擋切換")
        XCTAssertNotNil(wakes.record(for: c.id))
        workspace.onRateLimitEvent = nil
        workspace.quotaWakes = wakes
        wakes.cancelAndReset(for: c.id, reason: "清除前一案例")
        ClaudeAccountUsage.shared.invalidate(account.id)
        five(); blocked("未知時不切")
        XCTAssertNotNil(wakes.record(for: c.id)?.wakeAt)
        let env = try manager.checked(account.id, cwd: dir.path, probe: true, requireLogin: true)
        func quota(_ used: Int) throws {
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.timeZone = TimeZone(identifier: "UTC")
            fmt.dateFormat = "MMM d 'at' h:mma"
            let time = fmt.string(from: Date().addingTimeInterval(5400)).replacingOccurrences(of: "AM", with: "am").replacingOccurrences(of: "PM", with: "pm")
            try Data("Current session: \(used)% used · resets \(time) (UTC)\nCurrent week (all models): 0% used\n".utf8)
                .write(to: root.appendingPathComponent("usage-output"))
            ClaudeAccountUsage.shared.invalidate(account.id)
            ClaudeAccountUsage.shared.signedIn(account.id) { env }
            XCTAssertTrue(waitUntil { !ClaudeAccountUsage.shared.snapshot(for: account.id).isStale })
        }
        for used in [76, 100] {
            try quota(used)
            wakes.cancelAndReset(for: c.id, reason: "重建喚醒")
            five(); blocked("低於保留量或用完")
            XCTAssertNotNil(wakes.record(for: c.id)?.wakeAt)
        }
        try quota(75)
        ClaudeAccountUsage.shared.markLimited(account.id)
        five(); blocked("備援剛收到限額事件，舊快照不可用")
        XCTAssertNotNil(wakes.record(for: c.id)?.wakeAt)
        try quota(75)
        wakes.cancelAndReset(for: c.id, reason: "重建每週事件")
        workspace.hasScheduleOrHandoff = { $0 == c.id }
        hit(); blocked("另有排程或交接")
        XCTAssertEqual(wakes.record(for: c.id)?.unscheduledLimitKind, .weeklyOrDateLimit)
        workspace.hasScheduleOrHandoff = { _ in false }
        let registration = ClaudeSessions.home.appendingPathComponent("sessions/\(getpid()).json")
        try FileManager.default.createDirectory(at: registration.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["sessionId": c.claudeSession.uuidString, "pid": getpid()]).write(to: registration)
        hit(); blocked("外部程序")
        XCTAssertEqual(wakes.record(for: c.id)?.unscheduledLimitKind, .weeklyOrDateLimit)
        XCTAssertEqual(QuotaWakeStore(fileURL: wakeURL).record(for: c.id)?.unscheduledLimitKind, .weeklyOrDateLimit)
        try FileManager.default.moveItem(at: registration, to: dir.appendingPathComponent("old-registration"))
        chat.permissionMode = "bypassPermissions"
        hit(); blocked("權限")
        chat.permissionMode = "default"
        _ = try inbox.append(id: "queued", text: "test", wireText: "test", quotes: [], filePaths: [], images: [], transcriptURLs: [])
        hit(); blocked("寄件匣")
        try inbox.remove(ids: ["queued"])
        hit()
        chat.processClaudeEvent(line: "", event: ["type": "assistant"])
        XCTAssertEqual(chat.status, .working)
        blocked("忙碌")
        hit()
        chat.processClaudeEvent(line: "", event: ["type": "control_request", "request_id": "test", "request": ["subtype": "can_use_tool"]])
        XCTAssertTrue(chat.hasPendingPermission)
        blocked("等待權限")
        chat.processClaudeEvent(line: "", event: ["type": "result"])
        try FileManager.default.moveItem(at: source, to: dir.appendingPathComponent("fixture"))
        XCTAssertTrue(pane.sendText("test"))
        guard waitUntil({ pane.fallbackButton != nil }) else { return XCTFail("未出現繼續按鈕") }
        XCTAssertNil(wakes.record(for: c.id))
        XCTAssertNil(QuotaWakeStore(fileURL: wakeURL).record(for: c.id))
        let restored = try XCTUnwrap(Store(directory: dir).conversation(c.id))
        XCTAssertNil(restored.claudeFallbackID)
        XCTAssertEqual(restored.claudeAccountID, account.id)
        XCTAssertEqual(restored.maxTrip?.window, .weekly)
        XCTAssertEqual(restored.claudeAwaitingResume, c.claudeSession)
        XCTAssertTrue(manager.select(conversationID: c.id, accountID: nil)?.contains("不能切回") == true)
        let launches = root.appendingPathComponent("launches")
        let sent = root.appendingPathComponent("sent")
        XCTAssertFalse(FileManager.default.fileExists(atPath: launches.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sent.path))
        let before = try Data(contentsOf: source)
        let dest = try store.accountTranscript(restored)
        XCTAssertEqual(try Data(contentsOf: dest), before)
        pane.fallbackButton?.performClick(nil)
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: sent.path) })
        XCTAssertEqual(try String(contentsOf: launches), "--resume " + c.claudeSession.uuidString.lowercased() + "\n")
        XCTAssertTrue(try String(contentsOf: sent).contains("請先核對已完成的工作"))
        XCTAssertEqual(try Data(contentsOf: source), before)
        XCTAssertNotEqual(try Data(contentsOf: dest), before)
        XCTAssertNil(pane.fallbackButton)
        XCTAssertNil(Store(directory: dir).conversation(c.id)?.claudeAwaitingResume)
        try waitUntil { chat.status == .idle && !chat.hasUnacknowledgedInput }
        let now = Date()
        let windows = ["session", "week (all models)"].map {
            ClaudeUsageWindow(name: $0, usedPercent: 0, resetAt: now.addingTimeInterval(3600), sourceTimeZone: nil)
        }
        ClaudeAccountUsage.shared.beginDefault()(windows)
        defer { ClaudeAccountUsage.shared.invalidate(nil) }
        try Data().write(to: ClaudeSessions.home.appendingPathComponent("ready"))
        store.conversations[0].maxTrip = MaxTrip(target: account.id, session: c.claudeSession, window: .weekly,
                                                left: now.addingTimeInterval(-2000), reset: now.addingTimeInterval(-10))
        chat.processClaudeEvent(line: "", event: ["type":"assistant"])
        pane.checkMaxQuota()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(chat.claudeAccountID, account.id)
        chat.processClaudeEvent(line: "", event: ["type":"result"])
        let beforeReturn = try Data(contentsOf: dest)
        pane.checkMaxQuota()
        XCTAssertTrue(waitUntil { chat.claudeAccountID == nil })
        XCTAssertEqual(try Data(contentsOf: source), beforeReturn)
        XCTAssertEqual(store.conversation(c.id)?.claudeFallbackID, account.id)
        XCTAssertEqual(store.conversation(c.id)?.automaticMoves?.count, 2)
        XCTAssertNil(store.conversation(c.id)?.maxTrip)
        XCTAssertFalse(chat.isRunning)
        budget(43)
        pane.setWindow(.daily, enabled: true)
        XCTAssertTrue(waitUntil { chat.claudeAccountID == account.id })
        XCTAssertEqual(store.conversation(c.id)?.maxTrip?.window, .daily)
        XCTAssertFalse(chat.isRunning)
        var manualDone = false
        pane.switchClaudeHistory(to: nil, confirm: { _ in true }) { error in
            XCTAssertNil(error)
            manualDone = true
        }
        XCTAssertTrue(waitUntil { manualDone })
        XCTAssertNil(store.conversation(c.id)?.maxTrip)
        pane.setFallback(account.id)
        pane.setWindow(.five, enabled: true)
        five()
        XCTAssertTrue(waitUntil { chat.claudeAccountID == account.id })
        XCTAssertEqual(store.conversation(c.id)?.maxTrip?.window, .five)
        XCTAssertNotNil(pane.fallbackButton)
        XCTAssertNil(wakes.record(for: c.id))
        XCTAssertFalse(chat.isRunning)
        XCTAssertTrue(try XCTUnwrap(Store(directory: dir).conversation(c.id)).atSwitchLimit(Date()))
    }

    func testRateLimitEventDetectionAndTimeParsingFormats() throws {
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))

        // 精確事件條件：type=assistant, isApiErrorMessage=true, error=rate_limit, apiErrorStatus=429, model="<synthetic>"
        XCTAssertTrue(QuotaLimitParser.isRateLimitEvent(makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")))
        XCTAssertFalse(QuotaLimitParser.isRateLimitEvent(makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am", status: 500)))
        XCTAssertFalse(QuotaLimitParser.isRateLimitEvent(makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am", model: "claude-sonnet-4-5")))
        XCTAssertFalse(QuotaLimitParser.isRateLimitEvent(makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am", error: "overloaded")))
        XCTAssertFalse(QuotaLimitParser.isRateLimitEvent(makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am", isApiError: false)))

        // 3:50am (Asia/Taipei)：同一天
        let nowSameDay = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
        if case .scheduled(let resetAt, let wakeAt, let tzID) = QuotaLimitParser.parse(
            text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)",
            now: nowSameDay,
            defaultTimeZone: utc
        ) {
            XCTAssertEqual(tzID, "Asia/Taipei")
            XCTAssertEqual(resetAt, makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 50, tz: taipei))
            XCTAssertEqual(wakeAt, resetAt.addingTimeInterval(90))
        } else {
            XCTFail("應解析 3:50am (Asia/Taipei)")
        }

        // 4am 無時區（使用注入的 defaultTimeZone）
        let nowAfternoon = makeDate(year: 2026, month: 12, day: 2, hour: 15, minute: 10, tz: taipei)
        if case .scheduled(let resetAt, let wakeAt, _) = QuotaLimitParser.parse(
            text: "You've hit your 5-hour limit · resets 4am",
            now: nowAfternoon,
            defaultTimeZone: taipei
        ) {
            // 已過今天 04:00 → 跨午夜到隔天 04:00
            XCTAssertEqual(resetAt, makeDate(year: 2026, month: 12, day: 3, hour: 4, minute: 0, tz: taipei))
            XCTAssertEqual(wakeAt, resetAt.addingTimeInterval(90))
        } else {
            XCTFail("應解析跨午夜 4am")
        }

        // 12am（午夜 00:00）
        let nowNight = makeDate(year: 2026, month: 12, day: 2, hour: 22, minute: 30, tz: taipei)
        if case .scheduled(let resetAt, let wakeAt, _) = QuotaLimitParser.parse(
            text: "Limit reached · resets 12am (Asia/Taipei)",
            now: nowNight,
            defaultTimeZone: taipei
        ) {
            XCTAssertEqual(resetAt, makeDate(year: 2026, month: 12, day: 3, hour: 0, minute: 0, tz: taipei))
            XCTAssertEqual(wakeAt, resetAt.addingTimeInterval(90))
        } else {
            XCTFail("應解析 12am 為隔天 00:00")
        }

        // 12pm（中午 12:00）
        let nowMorning = makeDate(year: 2026, month: 12, day: 2, hour: 10, minute: 0, tz: taipei)
        if case .scheduled(let resetAt, _, _) = QuotaLimitParser.parse(
            text: "resets 12pm (UTC+8)",
            now: nowMorning,
            defaultTimeZone: utc
        ) {
            XCTAssertEqual(resetAt, makeDate(year: 2026, month: 12, day: 2, hour: 12, minute: 0, tz: taipei))
        } else {
            XCTFail("應解析 12pm (UTC+8) 為 12:00")
        }

        // 12:30am 與 4:05 PM
        if case .scheduled(let r1, _, _) = QuotaLimitParser.parse(text: "resets 12:30am", now: nowNight, defaultTimeZone: taipei) {
            XCTAssertEqual(r1, makeDate(year: 2026, month: 12, day: 3, hour: 0, minute: 30, tz: taipei))
        } else {
            XCTFail("應解析 12:30am")
        }
        if case .scheduled(let r2, _, _) = QuotaLimitParser.parse(text: "resets 4:05 PM.", now: nowMorning, defaultTimeZone: taipei) {
            XCTAssertEqual(r2, makeDate(year: 2026, month: 12, day: 2, hour: 16, minute: 5, tz: taipei))
        } else {
            XCTFail("應解析 4:05 PM.")
        }

        // 每週上限（帶日期／weekly）只通知不排程
        for weekly in [
            "You've hit your weekly limit · resets Dec 5 at 4pm (Asia/Taipei)",
            "You've hit your 5-hour limit · resets 3:50am Dec 5 (Asia/Taipei)",
            "You've hit your limit · resets Monday 9am",
            "You've hit your limit · resets 2026-12-08 10am",
        ] {
            if case .weeklyOrDateLimit = QuotaLimitParser.parse(text: weekly, now: nowMorning, defaultTimeZone: taipei) {
                // ok
            } else {
                XCTFail("應辨識為每週或帶日期上限：\(weekly)")
            }
        }

        // 無法解析格式
        for invalid in [
            "Rate limited without reset time",
            "resets 25:00am",
            "resets 3:50am (Mars/Olympus)",
            "resets 3:50am unexpected_word",
        ] {
            if case .unparseable = QuotaLimitParser.parse(text: invalid, now: nowMorning, defaultTimeZone: taipei) {
                // ok
            } else {
                XCTFail("無效格式應回 unparseable：\(invalid)")
            }
        }
    }

    // MARK: - 2. 只有總指揮與區長排程

    func testOnlyCommanderAndAreaLeadAreEligible() throws {
        let dir = try makeTempDir(prefix: "quotawake-roles")
        let st = Store(directory: dir)
        st.projects = []; st.conversations = []; st.sessions = []; st.groups = []; st.status = [:]

        let root = ConvGroup(name: "總指揮組")
        var area = ConvGroup(name: "施工班", parentID: root.id)
        let proj = Project(name: "p", path: dir.path, groupID: root.id)

        var chief = Conversation(projectID: proj.id, title: "總指揮")
        chief.groupID = root.id
        var areaLead = Conversation(projectID: proj.id, title: "區長")
        areaLead.groupID = area.id
        area.areaLeadID = areaLead.id
        var member = Conversation(projectID: proj.id, title: "一般成員")
        member.groupID = area.id
        var codexChief = Conversation(projectID: proj.id, title: "Codex總指揮")
        codexChief.groupID = root.id
        codexChief.model = "codex:gpt-6-luna"
        var archivedLead = Conversation(projectID: proj.id, title: "封存區長")
        archivedLead.groupID = area.id
        archivedLead.manualArchive = true

        st.groups = [root, area]
        st.projects = [proj]
        st.conversations = [chief, areaLead, member, codexChief, archivedLead]
        st.sessions = [
            SessionLayout(name: "主組", windows: [], groups: [root.id], chief: chief.id),
            SessionLayout(name: "非Claude", windows: [], groups: [root.id], chief: codexChief.id),
        ]

        XCTAssertEqual(st.quotaWakeRole(for: chief.id), .commander)
        XCTAssertEqual(st.quotaWakeRole(for: areaLead.id), .areaLead)
        XCTAssertNil(st.quotaWakeRole(for: member.id))
        XCTAssertNil(st.quotaWakeRole(for: codexChief.id))
        XCTAssertNil(st.quotaWakeRole(for: archivedLead.id))

        let storeURL = dir.appendingPathComponent(QuotaWakeStore.defaultFileName)
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
        let wakeStore = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        wakeStore.roleOf = { st.quotaWakeRole(for: $0) }

        let evt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
        XCTAssertEqual(wakeStore.handleRateLimitEvent(evt, for: member.id), .ignoredIneligible)
        XCTAssertEqual(wakeStore.handleRateLimitEvent(evt, for: codexChief.id), .ignoredIneligible)
        XCTAssertNil(wakeStore.record(for: member.id))
        XCTAssertNil(wakeStore.record(for: codexChief.id))

        if case .scheduled = wakeStore.handleRateLimitEvent(evt, for: chief.id) {} else { XCTFail("總指揮應排程") }
        if case .scheduled = wakeStore.handleRateLimitEvent(evt, for: areaLead.id) {} else { XCTFail("區長應排程") }
        XCTAssertEqual(wakeStore.record(for: chief.id)?.role, .commander)
        XCTAssertEqual(wakeStore.record(for: areaLead.id)?.role, .areaLead)
    }

    // MARK: - 3. 先落盤再送、寫檔失敗不送、損壞檔保護原檔

    func testPersistAttemptsBeforeSendAndWriteFailureAbortsSend() throws {
        let dir = try makeTempDir(prefix: "quotawake-persist")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
        let storeURL = dir.appendingPathComponent(QuotaWakeStore.defaultFileName)
        let chiefID = UUID()

        let wakeStore = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        wakeStore.roleOf = { $0 == chiefID ? .commander : nil }
        wakeStore.preflight = { _ in .ready }

        let evt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
        _ = wakeStore.handleRateLimitEvent(evt, for: chiefID)

        // 先驗證寫檔失敗時不送出、attempts 仍為 0
        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: taipei)
        var deliverCalledOnWriteFailure = false
        wakeStore.writeOverride = { _, _ in false }
        wakeStore.deliver = { _, _ in
            deliverCalledOnWriteFailure = true
            return true
        }
        let sentWhenWriteFailed = wakeStore.tick()
        XCTAssertTrue(sentWhenWriteFailed.isEmpty)
        XCTAssertFalse(deliverCalledOnWriteFailure, "寫入 quota-wakes.json 失敗時絕不可送出")
        XCTAssertEqual(wakeStore.record(for: chiefID)?.attempts, 0)
        XCTAssertNotNil(wakeStore.record(for: chiefID)?.wakeAt)

        // 恢復寫入：在 deliver 回呼當下檢查磁碟檔案必須已經落盤 attempts = 1 且 wakeAt 已清空
        wakeStore.writeOverride = nil
        var diskAttemptsDuringDeliver: Int?
        var diskWakeAtPresentDuringDeliver: Bool?
        var deliveredMessages: [String] = []
        wakeStore.deliver = { _, msg in
            deliveredMessages.append(msg)
            if let obj = try? self.readQuotaWakeFile(at: storeURL),
               let rows = obj["records"] as? [[String: Any]],
               let first = rows.first {
                diskAttemptsDuringDeliver = first["attempts"] as? Int
                diskWakeAtPresentDuringDeliver = first["wakeAt"] != nil
            }
            return true
        }

        let sent = wakeStore.tick()
        XCTAssertEqual(sent, [chiefID])
        XCTAssertEqual(diskAttemptsDuringDeliver, 1, "deliver 執行前 attempts=1 必須已經寫進磁碟")
        XCTAssertEqual(diskWakeAtPresentDuringDeliver, false, "deliver 執行前 wakeAt 必須已清除落盤")
        XCTAssertEqual(deliveredMessages, [QuotaWakeStore.continueMessage])

        // 損壞的 quota-wakes.json：保留原檔、記 EventLog、不送
        let corruptURL = dir.appendingPathComponent("corrupt-quota-wakes.json")
        let rawCorrupt = Data("{broken json".utf8)
        try rawCorrupt.write(to: corruptURL)
        loggedEvents.removeAll()
        let corruptStore = QuotaWakeStore(fileURL: corruptURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        corruptStore.roleOf = { _ in .commander }
        XCTAssertTrue(corruptStore.protectOriginal)
        XCTAssertEqual(corruptStore.handleRateLimitEvent(evt, for: chiefID), .ignoredProtected)
        XCTAssertTrue(corruptStore.tick().isEmpty)
        XCTAssertEqual(try Data(contentsOf: corruptURL), rawCorrupt)
        XCTAssertTrue(loggedEvents.contains { $0.0 == "額度續做" })
    }

    // MARK: - 4. 重撞不歸零、總共最多 2 次（+10 分鐘後第 2 次）

    func testMaxTwoAttemptsAcrossRehitsWithoutResettingCounter() throws {
        let dir = try makeTempDir(prefix: "quotawake-max2")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
        let storeURL = dir.appendingPathComponent(QuotaWakeStore.defaultFileName)
        let chiefID = UUID()

        let wakeStore = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        wakeStore.roleOf = { $0 == chiefID ? .commander : nil }
        wakeStore.preflight = { _ in .ready }
        var deliveredCount = 0
        wakeStore.deliver = { _, _ in deliveredCount += 1; return true }

        let evt1 = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
        _ = wakeStore.handleRateLimitEvent(evt1, for: chiefID)

        // 首次到點送出（第 1 次）；成功後不自動排第 2 次
        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 51, second: 30, tz: taipei)
        XCTAssertEqual(wakeStore.tick(), [chiefID])
        XCTAssertEqual(deliveredCount, 1)
        XCTAssertEqual(wakeStore.record(for: chiefID)?.attempts, 1)
        XCTAssertNil(wakeStore.record(for: chiefID)?.wakeAt, "首次成功後不應再排第 2 次")

        // 第 1 次送出後又撞上限（3:55am，重置時間仍是 3:50am→會跳隔天 或 4:00am）：
        // 絕不歸零 attempts，且第 2 次至少等 10 分鐘
        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 55, tz: taipei)
        let evt2 = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 4:00am (Asia/Taipei)")
        if case .scheduled(let wake2, let attemptsAtHit) = wakeStore.handleRateLimitEvent(evt2, for: chiefID) {
            XCTAssertEqual(attemptsAtHit, 1, "重撞時不可歸零 attempts")
            XCTAssertEqual(wake2, now.addingTimeInterval(QuotaWakeStore.retryDelaySeconds))
        } else {
            XCTFail("首次送出後重撞應排入第 2 次")
        }

        // 滿 9 分鐘還沒到 10 分鐘不送
        now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 4, tz: taipei)
        XCTAssertTrue(wakeStore.tick().isEmpty)

        // 滿 10 分鐘送出第 2 次
        now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 5, tz: taipei)
        XCTAssertEqual(wakeStore.tick(), [chiefID])
        XCTAssertEqual(deliveredCount, 2)
        XCTAssertEqual(wakeStore.record(for: chiefID)?.attempts, 2)

        // 用完 2 次後再撞上限：停手、不歸零、不再送
        now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 10, tz: taipei)
        var notices: [(String, Bool)] = []
        wakeStore.notifyPane = { _, msg, unread in notices.append((msg, unread)) }
        XCTAssertEqual(wakeStore.handleRateLimitEvent(evt2, for: chiefID), .exhausted)
        XCTAssertEqual(wakeStore.record(for: chiefID)?.attempts, 2)
        XCTAssertNil(wakeStore.record(for: chiefID)?.wakeAt)
        XCTAssertTrue(notices.contains { $0.1 == true })

        now = makeDate(year: 2026, month: 12, day: 2, hour: 12, minute: 0, tz: taipei)
        XCTAssertTrue(wakeStore.tick().isEmpty)
        XCTAssertEqual(deliveredCount, 2)
    }

    // MARK: - 5. 過期 6 小時內補送、超過 6 小時不送

    func testOverdueWithinSixHoursDeliversAndOverSixHoursSkips() throws {
        let dir = try makeTempDir(prefix: "quotawake-overdue")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let hitTime = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
        var now = hitTime
        let wakeAt = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 51, second: 30, tz: taipei)

        // A：過期 5 小時 59 分（6 小時內）→ 補送一次
        let idWithin = UUID()
        let storeA = QuotaWakeStore(fileURL: dir.appendingPathComponent("a.json"), nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        storeA.roleOf = { _ in .commander }
        storeA.preflight = { _ in .ready }
        var sentA = 0
        storeA.deliver = { _, _ in sentA += 1; return true }
        _ = storeA.handleRateLimitEvent(makeRateLimitEvent(text: "resets 3:50am (Asia/Taipei)"), for: idWithin)

        now = wakeAt.addingTimeInterval(5 * 3600 + 59 * 60)
        XCTAssertEqual(storeA.tick(), [idWithin])
        XCTAssertEqual(sentA, 1)

        // B：過期 6 小時 1 秒 → 不送，標記並寫待讀通知
        now = hitTime
        let idOver = UUID()
        let storeB = QuotaWakeStore(fileURL: dir.appendingPathComponent("b.json"), nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        storeB.roleOf = { _ in .areaLead }
        storeB.preflight = { _ in .ready }
        var sentB = 0
        var paneNotices: [(String, Bool)] = []
        storeB.deliver = { _, _ in sentB += 1; return true }
        storeB.notifyPane = { _, msg, unread in paneNotices.append((msg, unread)) }
        _ = storeB.handleRateLimitEvent(makeRateLimitEvent(text: "resets 3:50am (Asia/Taipei)"), for: idOver)

        now = wakeAt.addingTimeInterval(6 * 3600 + 1)
        XCTAssertTrue(storeB.tick().isEmpty)
        XCTAssertEqual(sentB, 0)
        XCTAssertNil(storeB.record(for: idOver)?.wakeAt)
        XCTAssertNotNil(storeB.record(for: idOver)?.expiredNotifiedAt)
        XCTAssertTrue(paneNotices.contains { $0.1 == true })
    }

    // MARK: - 6. 多格同時到點錯開 30 秒

    func testMultipleRoomsDueTogetherStaggeredByThirtySeconds() throws {
        let dir = try makeTempDir(prefix: "quotawake-stagger")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
        let storeURL = dir.appendingPathComponent(QuotaWakeStore.defaultFileName)
        let id1 = UUID()
        let id2 = UUID()

        let wakeStore = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        wakeStore.roleOf = { _ in .commander }
        wakeStore.preflight = { _ in .ready }
        var order: [UUID] = []
        wakeStore.deliver = { id, _ in order.append(id); return true }

        let evt = makeRateLimitEvent(text: "resets 3:50am (Asia/Taipei)")
        _ = wakeStore.handleRateLimitEvent(evt, for: id1)
        _ = wakeStore.handleRateLimitEvent(evt, for: id2)

        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 51, second: 30, tz: taipei)
        let firstTick = wakeStore.tick()
        XCTAssertEqual(firstTick.count, 1)

        // 經過 29 秒仍不得送第二格
        now = now.addingTimeInterval(29)
        XCTAssertTrue(wakeStore.tick().isEmpty)

        // 滿 30 秒送第二格
        now = now.addingTimeInterval(1)
        let secondTick = wakeStore.tick()
        XCTAssertEqual(secondTick.count, 1)
        XCTAssertEqual(Set(order), Set([id1, id2]))
    }

    // MARK: - 7. 送前檢查（不存在／封存／暫失資格／非閒置／別處進行）

    func testPreflightChecksBeforeDelivery() throws {
        let dir = try makeTempDir(prefix: "quotawake-preflight")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
        let storeURL = dir.appendingPathComponent(QuotaWakeStore.defaultFileName)
        let idBusyThenReady = UUID()
        let idArchived = UUID()
        let idNonClaude = UUID()

        let wakeStore = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        wakeStore.roleOf = { _ in .commander }

        var busyOrElsewhere = true
        var nonClaudePreflightCalls = 0
        wakeStore.preflight = { id in
            if id == idArchived { return .drop(reason: "聊天室已封存") }
            if id == idNonClaude {
                nonClaudePreflightCalls += 1
                return .cancelKeepAttempts(reason: "已改為非 Claude 引擎")
            }
            return busyOrElsewhere ? .deferRetry(reason: "對話正在別處進行") : .ready
        }
        var delivered: [UUID] = []
        wakeStore.deliver = { id, _ in delivered.append(id); return true }

        let evt = makeRateLimitEvent(text: "resets 3:50am (Asia/Taipei)")
        _ = wakeStore.handleRateLimitEvent(evt, for: idBusyThenReady)
        _ = wakeStore.handleRateLimitEvent(evt, for: idArchived)
        _ = wakeStore.handleRateLimitEvent(evt, for: idNonClaude)

        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: taipei)
        loggedEvents.removeAll()
        XCTAssertTrue(wakeStore.tick().isEmpty)
        XCTAssertNil(wakeStore.record(for: idArchived), "封存／不存在應移除紀錄")
        let nonClaudeRecord = try XCTUnwrap(wakeStore.record(for: idNonClaude), "非 Claude 等暫時不符條件應只取消排程、保留紀錄")
        XCTAssertEqual(nonClaudeRecord.attempts, 0)
        XCTAssertNil(nonClaudeRecord.wakeAt)
        XCTAssertNil(nonClaudeRecord.resetAt)
        XCTAssertEqual(nonClaudePreflightCalls, 1)
        let nonClaudeTag = "對話 \(idNonClaude.uuidString.prefix(8).uppercased())"
        XCTAssertEqual(loggedEvents.filter { $0.1.contains(nonClaudeTag) }.count, 1)
        XCTAssertEqual(wakeStore.record(for: idBusyThenReady)?.attempts, 0, "暫緩不可消耗次數")
        XCTAssertNotNil(wakeStore.record(for: idBusyThenReady)?.wakeAt)

        busyOrElsewhere = false
        XCTAssertEqual(wakeStore.tick(), [idBusyThenReady])
        XCTAssertEqual(delivered, [idBusyThenReady])
        XCTAssertEqual(nonClaudePreflightCalls, 1, "已取消排程的紀錄不應在後續 tick 重複進 preflight")
        XCTAssertEqual(loggedEvents.filter { $0.1.contains(nonClaudeTag) }.count, 1, "已取消排程的紀錄不應重複寫通知")
    }

    // MARK: - 8. 兩種取消條件與「撞上限事件本身不取消」

    func testCancellationSemanticsAndRateLimitEventDoesNotCancelItself() throws {
        let dir = try makeTempDir(prefix: "quotawake-cancel")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
        let st = Store(directory: dir)
        st.projects = []; st.conversations = []; st.sessions = []; st.groups = []; st.status = [:]

        let root = ConvGroup(name: "根組")
        let proj = Project(name: "p", path: dir.path, groupID: root.id)
        var chief = Conversation(projectID: proj.id, title: "總指揮")
        chief.groupID = root.id
        st.groups = [root]
        st.projects = [proj]
        st.conversations = [chief]
        st.sessions = [SessionLayout(name: "測試", windows: [], groups: [root.id], chief: chief.id)]

        let wakeStore = QuotaWakeStore(
            fileURL: dir.appendingPathComponent(QuotaWakeStore.defaultFileName),
            nowProvider: { now },
            defaultTimeZoneProvider: { taipei }
        )
        wakeStore.roleOf = { st.quotaWakeRole(for: $0) }
        wakeStore.preflight = { _ in .ready }
        wakeStore.deliver = { _, _ in true }

        st.onConversationArchived = { id in wakeStore.cancelAndReset(for: id, reason: "封存") }
        st.onConversationRemoved = { id in wakeStore.cancelAndReset(for: id, reason: "刪除") }

        let session = ChatSession(claudeSession: chief.claudeSession, directory: dir.path)
        session.onRateLimitEvent = { event in _ = wakeStore.handleRateLimitEvent(event, for: chief.id) }
        session.onIncomingCrossSessionMessage = {
            wakeStore.cancelScheduledWakeKeepingAttempts(for: chief.id, reason: "收到跨聊天室訊息")
        }

        // 1. 透過真實 ChatSession.processClaudeEvent 收到限額 + result：不可因自己收尾或轉狀態而取消排程
        let limitEvent = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
        let limitData = try JSONSerialization.data(withJSONObject: limitEvent)
        let limitLine = try XCTUnwrap(String(data: limitData, encoding: .utf8))
        session.processClaudeEvent(line: limitLine, event: limitEvent)
        session.processClaudeEvent(line: #"{"type":"result","is_error":true}"#, event: ["type": "result", "is_error": true])
        XCTAssertNotNil(wakeStore.record(for: chief.id)?.wakeAt, "撞上限事件本身與伴隨 result 不可取消排程")

        // 先讓第 1 次到點送出，attempts 變成 1
        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: taipei)
        XCTAssertEqual(wakeStore.tick(), [chief.id])
        XCTAssertEqual(wakeStore.record(for: chief.id)?.attempts, 1)

        // 再撞一次（attempts 仍為 1，排入第 2 次）
        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 55, tz: taipei)
        session.processClaudeEvent(line: limitLine, event: limitEvent)
        XCTAssertNotNil(wakeStore.record(for: chief.id)?.wakeAt)

        // 2. 收到跨聊天室訊息：只取消這次排程時間，保留 attempts == 1
        let crossObj: [String: Any] = [
            "type": "user",
            "message": ["role": "user", "content": "<cross-session-message from=\"abc\">hi</cross-session-message>"],
        ]
        let crossLine = String(decoding: try JSONSerialization.data(withJSONObject: crossObj), as: UTF8.self)
        session.processClaudeEvent(line: crossLine, event: crossObj)
        XCTAssertNil(wakeStore.record(for: chief.id)?.wakeAt)
        XCTAssertEqual(wakeStore.record(for: chief.id)?.attempts, 1, "跨聊天室訊息不可將次數歸零")

        // 3. 使用者本人送出訊息：移除整筆紀錄並歸零次數
        now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 0, tz: taipei)
        session.processClaudeEvent(line: limitLine, event: limitEvent)
        XCTAssertEqual(wakeStore.record(for: chief.id)?.attempts, 1)
        wakeStore.cancelAndReset(for: chief.id, reason: "使用者送出訊息")
        XCTAssertNil(wakeStore.record(for: chief.id), "使用者本人送訊必須清除紀錄並歸零次數")

        // 4. 封存與刪除亦會移除紀錄
        _ = wakeStore.handleRateLimitEvent(limitEvent, for: chief.id)
        XCTAssertNotNil(wakeStore.record(for: chief.id))
        st.setArchived(chief.id, true)
        XCTAssertNil(wakeStore.record(for: chief.id))

        st.setArchived(chief.id, false)
        _ = wakeStore.handleRateLimitEvent(limitEvent, for: chief.id)
        XCTAssertNotNil(wakeStore.record(for: chief.id))
        st.removeConversation(chief.id)
        XCTAssertNil(wakeStore.record(for: chief.id))
    }

    // MARK: - 9. 假引擎＋假時鐘演練「重開後到點送一次」

    func testRestartPersistenceAndDeliverOnceWithFakeClock() throws {
        let dir = try makeTempDir(prefix: "quotawake-reopen")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let storeURL = dir.appendingPathComponent(QuotaWakeStore.defaultFileName)
        let chiefID = UUID()
        let tHit = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)

        // 第一個實例：假引擎吐出 429 synthetic 限額事件，寫入 quota-wakes.json
        do {
            let store1 = QuotaWakeStore(fileURL: storeURL, nowProvider: { tHit }, defaultTimeZoneProvider: { taipei })
            store1.roleOf = { $0 == chiefID ? .commander : nil }
            let session = ChatSession(claudeSession: UUID(), directory: dir.path)
            session.onRateLimitEvent = { event in
                _ = store1.handleRateLimitEvent(event, for: chiefID)
            }
            let event = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
            let line = String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
            session.processClaudeEvent(line: line, event: event)
            XCTAssertNotNil(store1.record(for: chiefID)?.wakeAt)
        }

        // 第二個實例（模擬 App 重開）：從磁碟讀回排程，推進假時鐘到點 → 只送一次固定續做句
        var now2 = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 51, second: 29, tz: taipei)
        let store2 = QuotaWakeStore(fileURL: storeURL, nowProvider: { now2 }, defaultTimeZoneProvider: { taipei })
        store2.roleOf = { $0 == chiefID ? .commander : nil }
        store2.preflight = { _ in .ready }
        var deliveredPayloads: [String] = []
        store2.deliver = { id, msg in
            if id == chiefID { deliveredPayloads.append(msg) }
            return true
        }

        XCTAssertTrue(store2.tick().isEmpty, "差 1 秒到點前不應送出")
        now2 = now2.addingTimeInterval(1)
        XCTAssertEqual(store2.tick(), [chiefID])
        XCTAssertEqual(deliveredPayloads, [QuotaWakeStore.continueMessage])
        XCTAssertTrue(store2.tick().isEmpty, "同一筆不可重複送出")

        // 第三個實例（再次重開）：不重複送出
        let store3 = QuotaWakeStore(fileURL: storeURL, nowProvider: { now2.addingTimeInterval(60) }, defaultTimeZoneProvider: { taipei })
        store3.roleOf = { $0 == chiefID ? .commander : nil }
        store3.preflight = { _ in .ready }
        store3.deliver = { _, msg in deliveredPayloads.append(msg); return true }
        XCTAssertTrue(store3.tick().isEmpty)
        XCTAssertEqual(deliveredPayloads.count, 1)
    }

    // MARK: - 10. 角色暫時失去 → attempts 保留；之後再撞上限不會超過 2 次

    func testTemporaryRoleLossKeepsAttemptsAndCapsAtTwo() throws {
        let dir = try makeTempDir(prefix: "quotawake-role-loss")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)

        let st = Store(directory: dir)
        st.projects = []; st.conversations = []; st.sessions = []; st.groups = []; st.status = [:]

        let root = ConvGroup(name: "總指揮組")
        let proj = Project(name: "p", path: dir.path, groupID: root.id)
        var chief = Conversation(projectID: proj.id, title: "總指揮")
        chief.groupID = root.id
        st.groups = [root]
        st.projects = [proj]
        st.conversations = [chief]
        st.sessions = [SessionLayout(name: "主組", windows: [], groups: [root.id], chief: chief.id)]

        let storeURL = dir.appendingPathComponent(QuotaWakeStore.defaultFileName)
        let wakeStore = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        wakeStore.roleOf = { st.quotaWakeRole(for: $0) }

        var preflightCalls = 0
        wakeStore.preflight = { id in
            preflightCalls += 1
            guard let c = st.conversation(id) else {
                return .drop(reason: "聊天室不存在")
            }
            guard !st.isArchived(c) else {
                return .drop(reason: "聊天室已封存")
            }
            guard Store.isChat(c) else {
                return .cancelKeepAttempts(reason: "目前非聊天介面")
            }
            guard c.modelCategory == "claude" else {
                return .cancelKeepAttempts(reason: "已改為非 Claude 引擎")
            }
            guard st.quotaWakeRole(for: id) != nil else {
                return .cancelKeepAttempts(reason: "已不再是總指揮或區長")
            }
            return .ready
        }

        var deliveredCount = 0
        var paneNotices: [(String, Bool)] = []
        wakeStore.deliver = { _, _ in deliveredCount += 1; return true }
        wakeStore.notifyPane = { _, msg, unread in paneNotices.append((msg, unread)) }

        // 1. 首次撞上限並送出第 1 次 → attempts = 1
        let evt1 = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
        _ = wakeStore.handleRateLimitEvent(evt1, for: chief.id)
        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 51, second: 30, tz: taipei)
        XCTAssertEqual(wakeStore.tick(), [chief.id])
        XCTAssertEqual(deliveredCount, 1)
        XCTAssertEqual(wakeStore.record(for: chief.id)?.attempts, 1)
        XCTAssertNil(wakeStore.record(for: chief.id)?.wakeAt)

        // 2. 第 1 次送出後再撞上限 → 排程於 04:05:00（+10 分鐘），attempts = 1
        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 55, tz: taipei)
        let evt2 = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 4:00am (Asia/Taipei)")
        if case .scheduled(let wake2, let attemptsAtHit) = wakeStore.handleRateLimitEvent(evt2, for: chief.id) {
            XCTAssertEqual(attemptsAtHit, 1)
            XCTAssertEqual(wake2, makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 5, tz: taipei))
        } else {
            XCTFail("首次送出後重撞應排入第 2 次")
        }

        // 3. 到點前暫時失去總指揮角色
        st.sessions[0].chief = nil
        XCTAssertNil(st.quotaWakeRole(for: chief.id))

        // 4. 到點 tick：應取消排程時間但保留紀錄與 attempts == 1
        loggedEvents.removeAll()
        preflightCalls = 0
        paneNotices.removeAll()
        now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 5, tz: taipei)
        XCTAssertTrue(wakeStore.tick().isEmpty)
        XCTAssertEqual(deliveredCount, 1)

        let keptRecord = try XCTUnwrap(wakeStore.record(for: chief.id), "角色暫時失去不可刪除紀錄")
        XCTAssertEqual(keptRecord.attempts, 1, "角色暫時失去不可歸零 attempts")
        XCTAssertNil(keptRecord.wakeAt)
        XCTAssertNil(keptRecord.resetAt)

        let diskObj = try readQuotaWakeFile(at: storeURL)
        let diskRows = try XCTUnwrap(diskObj["records"] as? [[String: Any]])
        XCTAssertEqual(diskRows.count, 1)
        XCTAssertEqual(diskRows.first?["attempts"] as? Int, 1)
        XCTAssertNil(diskRows.first?["wakeAt"])

        XCTAssertEqual(preflightCalls, 1)
        XCTAssertTrue(paneNotices.isEmpty)
        XCTAssertEqual(loggedEvents.count, 1)
        XCTAssertEqual(loggedEvents.first?.0, "額度續做")

        // 5. 後續 tick 不得重複處理或重複寫通知
        now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 5, second: 15, tz: taipei)
        XCTAssertTrue(wakeStore.tick().isEmpty)
        now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 5, second: 30, tz: taipei)
        XCTAssertTrue(wakeStore.tick().isEmpty)
        XCTAssertEqual(preflightCalls, 1)
        XCTAssertEqual(loggedEvents.count, 1)
        XCTAssertTrue(paneNotices.isEmpty)

        // 6. 恢復總指揮角色並再次撞上限 → 仍接續已用 1 次，排入第 2 次（04:20:00）
        st.sessions[0].chief = chief.id
        XCTAssertEqual(st.quotaWakeRole(for: chief.id), .commander)

        now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 10, tz: taipei)
        let evt3 = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 4:15am (Asia/Taipei)")
        if case .scheduled(let wake3, let attemptsAfterRestore) = wakeStore.handleRateLimitEvent(evt3, for: chief.id) {
            XCTAssertEqual(attemptsAfterRestore, 1, "角色恢復後再撞不可歸零 attempts")
            XCTAssertEqual(wake3, now.addingTimeInterval(QuotaWakeStore.retryDelaySeconds))
        } else {
            XCTFail("角色恢復後重撞應排入第 2 次")
        }

        // 7. 到點送出第 2 次 → attempts = 2
        now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 20, tz: taipei)
        XCTAssertEqual(wakeStore.tick(), [chief.id])
        XCTAssertEqual(deliveredCount, 2)
        XCTAssertEqual(wakeStore.record(for: chief.id)?.attempts, 2)
        XCTAssertNil(wakeStore.record(for: chief.id)?.wakeAt)

        // 8. 再撞上限 → .exhausted，總送出次數絕不超過 2 次
        now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 25, tz: taipei)
        let evt4 = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 4:30am (Asia/Taipei)")
        XCTAssertEqual(wakeStore.handleRateLimitEvent(evt4, for: chief.id), .exhausted)
        XCTAssertEqual(wakeStore.record(for: chief.id)?.attempts, 2)
        XCTAssertNil(wakeStore.record(for: chief.id)?.wakeAt)

        now = makeDate(year: 2026, month: 12, day: 2, hour: 5, minute: 0, tz: taipei)
        XCTAssertTrue(wakeStore.tick().isEmpty)
        XCTAssertEqual(deliveredCount, 2)
    }

    // MARK: - 11. suspended 與 protectOriginal 停用狀態不承諾自動接續且標為未排程

    func testSuspendedAndProtectOriginalDoNotPromiseAndReportUnscheduled() throws {
        let dir = try makeTempDir(prefix: "quotawake-disabled")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
        let chiefID = UUID()
        let evt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")

        // (A) suspended == true 撞限額：不承諾「將於 ...」、通知含停用原因、team 不標 quotaWaiting、改標 hasUnscheduledRateLimit
        let suspendedURL = dir.appendingPathComponent("suspended-quota-wakes.json")
        let suspendedStore = QuotaWakeStore(fileURL: suspendedURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        suspendedStore.suspended = true
        suspendedStore.roleOf = { $0 == chiefID ? .commander : nil }
        suspendedStore.preflight = { _ in .ready }
        var suspendedDeliveries = 0
        suspendedStore.deliver = { _, _ in suspendedDeliveries += 1; return true }
        var suspendedNotices: [(UUID, String, Bool)] = []
        suspendedStore.notifyPane = { id, msg, unread in suspendedNotices.append((id, msg, unread)) }

        XCTAssertEqual(suspendedStore.handleRateLimitEvent(evt, for: chiefID), .ignoredSuspended)
        XCTAssertNil(suspendedStore.record(for: chiefID))
        XCTAssertFalse(suspendedStore.isWaitingForQuotaReset(chiefID))
        XCTAssertTrue(suspendedStore.hasUnscheduledRateLimit(chiefID))
        XCTAssertEqual(suspendedNotices.count, 1)
        XCTAssertEqual(suspendedNotices.first?.0, chiefID)
        XCTAssertEqual(suspendedNotices.first?.2, true)
        XCTAssertTrue(suspendedNotices.first?.1.contains("自動接續目前停用") == true)
        XCTAssertTrue(suspendedNotices.first?.1.contains("state.json") == true)
        XCTAssertTrue(suspendedNotices.first?.1.contains("請自行接續") == true)
        XCTAssertFalse(suspendedNotices.first?.1.contains("將於") == true)

        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: taipei)
        XCTAssertTrue(suspendedStore.tick().isEmpty)
        XCTAssertEqual(suspendedDeliveries, 0)

        // (B) 磁碟已有舊排程，但重開後 suspended == true：也不得標 quotaWaiting，改標 hasUnscheduledRateLimit，且 tick 不送
        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
        let persistedURL = dir.appendingPathComponent("persisted-quota-wakes.json")
        let writerStore = QuotaWakeStore(fileURL: persistedURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        writerStore.roleOf = { $0 == chiefID ? .commander : nil }
        if case .scheduled = writerStore.handleRateLimitEvent(evt, for: chiefID) {} else {
            XCTFail("應先寫入正常排程")
        }

        let reopenedSuspended = QuotaWakeStore(fileURL: persistedURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        reopenedSuspended.suspended = true
        reopenedSuspended.roleOf = { $0 == chiefID ? .commander : nil }
        reopenedSuspended.preflight = { _ in .ready }
        var reopenedDeliveries = 0
        reopenedSuspended.deliver = { _, _ in reopenedDeliveries += 1; return true }
        XCTAssertFalse(reopenedSuspended.isWaitingForQuotaReset(chiefID))
        XCTAssertTrue(reopenedSuspended.hasUnscheduledRateLimit(chiefID))
        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: taipei)
        XCTAssertTrue(reopenedSuspended.tick().isEmpty)
        XCTAssertEqual(reopenedDeliveries, 0)

        // (C) protectOriginal == true（quota-wakes.json 損壞）撞限額：保留原檔、不承諾「將於 ...」、通知含原因、不標 quotaWaiting
        let corruptURL = dir.appendingPathComponent("corrupt-quota-wakes.json")
        let rawCorrupt = Data("{broken json".utf8)
        try rawCorrupt.write(to: corruptURL)
        let corruptStore = QuotaWakeStore(fileURL: corruptURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        corruptStore.roleOf = { $0 == chiefID ? .commander : nil }
        var corruptNotices: [(UUID, String, Bool)] = []
        corruptStore.notifyPane = { id, msg, unread in corruptNotices.append((id, msg, unread)) }

        XCTAssertTrue(corruptStore.protectOriginal)
        XCTAssertEqual(corruptStore.handleRateLimitEvent(evt, for: chiefID), .ignoredProtected)
        XCTAssertFalse(corruptStore.isWaitingForQuotaReset(chiefID))
        XCTAssertTrue(corruptStore.hasUnscheduledRateLimit(chiefID))
        XCTAssertEqual(corruptNotices.count, 1)
        XCTAssertEqual(corruptNotices.first?.0, chiefID)
        XCTAssertEqual(corruptNotices.first?.2, true)
        XCTAssertTrue(corruptNotices.first?.1.contains("自動接續目前停用") == true)
        XCTAssertTrue(corruptNotices.first?.1.contains("quota-wakes.json") == true)
        XCTAssertTrue(corruptNotices.first?.1.contains("請自行接續") == true)
        XCTAssertFalse(corruptNotices.first?.1.contains("將於") == true)
        XCTAssertEqual(try Data(contentsOf: corruptURL), rawCorrupt)
    }

    // MARK: - 12. 排程寫檔失敗不得宣稱已排程且不留下待送排程

    func testScheduleWriteFailureDoesNotPromiseOrLeavePendingWake() throws {
        let dir = try makeTempDir(prefix: "quotawake-sched-write-fail")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
        let storeURL = dir.appendingPathComponent(QuotaWakeStore.defaultFileName)
        let chiefID = UUID()

        let wakeStore = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        wakeStore.roleOf = { $0 == chiefID ? .commander : nil }
        wakeStore.preflight = { _ in .ready }
        wakeStore.writeOverride = { _, _ in false }

        var notices: [(UUID, String, Bool)] = []
        wakeStore.notifyPane = { id, msg, unread in notices.append((id, msg, unread)) }
        var deliveredCount = 0
        wakeStore.deliver = { _, _ in deliveredCount += 1; return true }

        let evt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
        XCTAssertEqual(wakeStore.handleRateLimitEvent(evt, for: chiefID), .saveFailed)
        XCTAssertNil(wakeStore.record(for: chiefID))
        XCTAssertFalse(wakeStore.isWaitingForQuotaReset(chiefID))
        XCTAssertTrue(wakeStore.hasUnscheduledRateLimit(chiefID))
        XCTAssertEqual(notices.count, 1)
        XCTAssertEqual(notices.first?.2, true)
        XCTAssertTrue(notices.first?.1.contains("未排程自動接續") == true)
        XCTAssertFalse(notices.first?.1.contains("將於") == true)

        // 恢復寫入能力並推進時間到點：之前寫入失敗的紀錄不可出現在排程裡被送出
        wakeStore.writeOverride = nil
        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: taipei)
        XCTAssertTrue(wakeStore.tick().isEmpty)
        XCTAssertEqual(deliveredCount, 0)
    }

    // MARK: - 13. 取消後寫檔失敗不讓舊排程重開復活，且後續重試同步

    func testCancelWriteFailurePreventsResurrectionViaTombstoneAndRetriesSave() throws {
        let dir = try makeTempDir(prefix: "quotawake-cancel-write-fail")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let evt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")

        // (A) 主檔寫入失敗但旁路作廢檔成功：重開後讀回作廢紀錄，舊排程不復活，並在恢復寫入後完成同步
        do {
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let storeURL = dir.appendingPathComponent("a-quota-wakes.json")
            let chiefID = UUID()

            let store1 = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store1.roleOf = { $0 == chiefID ? .commander : nil }
            if case .scheduled = store1.handleRateLimitEvent(evt, for: chiefID) {} else {
                XCTFail("應先正常排程")
            }

            let cancelledURL = store1.cancelledFileURL
            store1.writeOverride = { data, url in
                if url == cancelledURL {
                    do {
                        try data.write(to: url, options: .atomic)
                        return true
                    } catch {
                        return false
                    }
                }
                return false
            }

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 10, tz: taipei)
            store1.cancelAndReset(for: chiefID, reason: "使用者送出訊息")
            XCTAssertNil(store1.record(for: chiefID))
            XCTAssertTrue(store1.unsaved)
            XCTAssertTrue(FileManager.default.fileExists(atPath: cancelledURL.path))
            let staleDisk = try readQuotaWakeFile(at: storeURL)
            XCTAssertEqual((staleDisk["records"] as? [[String: Any]])?.count, 1, "主檔仍為舊排程，模擬寫檔失敗")

            // 模擬重開 App（主檔依舊是舊排程，但旁路作廢檔存在）
            var now2 = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: taipei)
            let store2 = QuotaWakeStore(fileURL: storeURL, nowProvider: { now2 }, defaultTimeZoneProvider: { taipei })
            store2.roleOf = { $0 == chiefID ? .commander : nil }
            store2.preflight = { _ in .ready }
            var delivered2 = 0
            store2.deliver = { _, _ in delivered2 += 1; return true }

            XCTAssertNil(store2.record(for: chiefID), "重開後作廢紀錄應攔截舊排程復活")
            XCTAssertFalse(store2.isWaitingForQuotaReset(chiefID))
            XCTAssertTrue(store2.unsaved)

            // 主檔仍不可寫入時，tick 不得送出
            store2.writeOverride = { _, _ in false }
            XCTAssertTrue(store2.tick().isEmpty)
            XCTAssertEqual(delivered2, 0)

            // 恢復寫入後，tick 應先完成重試存檔、清掉作廢檔、且不送出
            store2.writeOverride = nil
            now2 = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 53, tz: taipei)
            XCTAssertTrue(store2.tick().isEmpty)
            XCTAssertEqual(delivered2, 0)
            XCTAssertFalse(store2.unsaved)
            XCTAssertFalse(FileManager.default.fileExists(atPath: cancelledURL.path))
            let syncedDisk = try readQuotaWakeFile(at: storeURL)
            XCTAssertEqual((syncedDisk["records"] as? [[String: Any]])?.count, 0)
        }

        // (B) 主檔與旁路作廢檔均寫入失敗：本次不送出、寫格內提示、之後 tick 重試存檔完成同步
        do {
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let storeURL = dir.appendingPathComponent("b-quota-wakes.json")
            let chiefID = UUID()

            let store3 = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store3.roleOf = { $0 == chiefID ? .commander : nil }
            store3.preflight = { _ in .ready }
            if case .scheduled = store3.handleRateLimitEvent(evt, for: chiefID) {} else {
                XCTFail("應先正常排程")
            }

            var notices: [(UUID, String, Bool)] = []
            var delivered3 = 0
            store3.notifyPane = { id, msg, unread in notices.append((id, msg, unread)) }
            store3.deliver = { _, _ in delivered3 += 1; return true }
            store3.writeOverride = { _, _ in false }

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 10, tz: taipei)
            store3.cancelAndReset(for: chiefID, reason: "使用者送出訊息")
            XCTAssertNil(store3.record(for: chiefID))
            XCTAssertTrue(store3.unsaved)
            XCTAssertEqual(notices.count, 1)
            XCTAssertEqual(notices.first?.2, true)
            XCTAssertTrue(notices.first?.1.contains("寫入磁碟失敗") == true)
            XCTAssertTrue(notices.first?.1.contains("本次不會送出") == true)

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, tz: taipei)
            XCTAssertTrue(store3.tick().isEmpty)
            XCTAssertEqual(delivered3, 0)

            store3.writeOverride = nil
            XCTAssertTrue(store3.tick().isEmpty)
            XCTAssertEqual(delivered3, 0)
            XCTAssertFalse(store3.unsaved)
            let syncedDisk = try readQuotaWakeFile(at: storeURL)
            XCTAssertEqual((syncedDisk["records"] as? [[String: Any]])?.count, 0)

            let store4 = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            XCTAssertNil(store4.record(for: chiefID))
        }
    }

    // MARK: - 14. 跨午夜 10 分鐘寬限邊界與異常清排程驗證（D / H）

    func testMidnightRolloverTenMinuteToleranceBoundary() throws {
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let text = "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)"

        // 目標 03:50:00，尚未到達（03:00:00）→ 同一天，wakeAt = 03:51:30
        let beforeTarget = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, second: 0, tz: taipei)
        if case .scheduled(let resetAt, let wakeAt, _) = QuotaLimitParser.parse(text: text, now: beforeTarget, defaultTimeZone: taipei) {
            XCTAssertEqual(resetAt, makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 50, second: 0, tz: taipei))
            XCTAssertEqual(wakeAt, resetAt.addingTimeInterval(QuotaLimitParser.wakeOffsetSeconds))
        } else {
            XCTFail("尚未到達 03:50 應排在當天")
        }

        // 目標早於現在 9 分 59 秒（03:59:59）→ 仍在 10 分鐘容忍窗內，維持同一天且 wakeAt 不早於現在
        let withinTolerance = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 59, second: 59, tz: taipei)
        if case .scheduled(let resetAt, let wakeAt, _) = QuotaLimitParser.parse(text: text, now: withinTolerance, defaultTimeZone: taipei) {
            XCTAssertEqual(resetAt, makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 50, second: 0, tz: taipei))
            XCTAssertEqual(wakeAt, withinTolerance, "落在容忍窗內的重置時間，排程時間不得早於現在")
        } else {
            XCTFail("早於現在 9 分 59 秒應維持當天")
        }

        // 目標剛好早於現在 10 分鐘（04:00:00）→ 不嚴格小於 cutoff，維持同一天且 wakeAt == now
        let exact10m = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 0, second: 0, tz: taipei)
        if case .scheduled(let resetAt, let wakeAt, _) = QuotaLimitParser.parse(text: text, now: exact10m, defaultTimeZone: taipei) {
            XCTAssertEqual(resetAt, makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 50, second: 0, tz: taipei))
            XCTAssertEqual(wakeAt, exact10m)
        } else {
            XCTFail("剛好早於現在 10 分鐘應維持當天")
        }

        // 目標早於現在超過 10 分鐘（04:00:01）→ 視為已過去，跨午夜到隔天 03:50:00
        let over10m = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 0, second: 1, tz: taipei)
        if case .scheduled(let resetAt, let wakeAt, _) = QuotaLimitParser.parse(text: text, now: over10m, defaultTimeZone: taipei) {
            let tomorrowReset = makeDate(year: 2026, month: 12, day: 3, hour: 3, minute: 50, second: 0, tz: taipei)
            XCTAssertEqual(resetAt, tomorrowReset)
            XCTAssertEqual(wakeAt, tomorrowReset.addingTimeInterval(QuotaLimitParser.wakeOffsetSeconds))
        } else {
            XCTFail("早於現在超過 10 分鐘應跨午夜到隔天")
        }

        // 跨午夜另一側：now = 12/3 00:02:00、目標 11:55pm → 7 分鐘前（容忍窗內），仍對應 12/2 23:55 且 wakeAt >= now
        let afterMidnightWithinWindow = makeDate(year: 2026, month: 12, day: 3, hour: 0, minute: 2, second: 0, tz: taipei)
        if case .scheduled(let resetAt, let wakeAt, _) = QuotaLimitParser.parse(
            text: "You've hit your 5-hour limit · resets 11:55pm (Asia/Taipei)",
            now: afterMidnightWithinWindow,
            defaultTimeZone: taipei
        ) {
            XCTAssertEqual(resetAt, makeDate(year: 2026, month: 12, day: 2, hour: 23, minute: 55, second: 0, tz: taipei))
            XCTAssertEqual(wakeAt, afterMidnightWithinWindow)
        } else {
            XCTFail("剛過午夜且在 10 分鐘容忍窗內，應辨識為前一晚 23:55")
        }

        // 超過 10 分鐘（00:05:01 vs 23:55）→ 應推向今天 23:55
        let afterMidnightPastWindow = makeDate(year: 2026, month: 12, day: 3, hour: 0, minute: 5, second: 1, tz: taipei)
        if case .scheduled(let resetAt, _, _) = QuotaLimitParser.parse(
            text: "You've hit your 5-hour limit · resets 11:55pm (Asia/Taipei)",
            now: afterMidnightPastWindow,
            defaultTimeZone: taipei
        ) {
            XCTAssertEqual(resetAt, makeDate(year: 2026, month: 12, day: 3, hour: 23, minute: 55, second: 0, tz: taipei))
        } else {
            XCTFail("超過 10 分鐘後應推向當天晚上 23:55")
        }
    }

    func testSameWindowRehitAfterFirstWakeSchedulesTenMinutesLaterInsteadOfNextDay() throws {
        let dir = try makeTempDir(prefix: "quotawake-rehit-window")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let chiefID = UUID()
        var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 40, second: 0, tz: taipei)

        let wakeStore = QuotaWakeStore(
            fileURL: dir.appendingPathComponent(QuotaWakeStore.defaultFileName),
            nowProvider: { now },
            defaultTimeZoneProvider: { taipei }
        )
        wakeStore.roleOf = { $0 == chiefID ? .commander : nil }
        wakeStore.preflight = { _ in .ready }
        wakeStore.deliver = { _, _ in true }

        let evt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
        guard case .scheduled = wakeStore.handleRateLimitEvent(evt, for: chiefID) else {
            return XCTFail("第 1 次撞限額應排程成功")
        }

        // 第 1 次在重置後 90 秒送出（03:51:30）
        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 51, second: 30, tz: taipei)
        XCTAssertEqual(wakeStore.tick(), [chiefID])
        XCTAssertEqual(wakeStore.record(for: chiefID)?.attempts, 1)

        // 第 1 次接續後於 03:52:00（距 03:50 已 120 秒 > 舊的 60 秒）再撞同一時段限額：
        // 不可被推到隔天，且第 2 次排程須 >= now 且至少間隔 10 分鐘（04:02:00）
        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 52, second: 0, tz: taipei)
        guard case .scheduled = wakeStore.handleRateLimitEvent(evt, for: chiefID) else {
            return XCTFail("同窗再撞應排入第 2 次接續")
        }
        let secondRecord = try XCTUnwrap(wakeStore.record(for: chiefID))
        XCTAssertEqual(secondRecord.resetAt, makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 50, second: 0, tz: taipei))
        let secondWakeAt = try XCTUnwrap(secondRecord.wakeAt)
        XCTAssertGreaterThanOrEqual(secondWakeAt, now)
        XCTAssertEqual(secondWakeAt, now.addingTimeInterval(QuotaWakeStore.retryDelaySeconds))

        // 跨午夜同窗再撞情境：23:55 重置，第 1 次 23:56:30 送出後，於 00:02:00 再撞同一時段限額
        let nightID = UUID()
        now = makeDate(year: 2026, month: 12, day: 2, hour: 23, minute: 50, second: 0, tz: taipei)
        wakeStore.roleOf = { ($0 == chiefID || $0 == nightID) ? .commander : nil }
        let nightEvt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 11:55pm (Asia/Taipei)")
        guard case .scheduled = wakeStore.handleRateLimitEvent(nightEvt, for: nightID) else {
            return XCTFail("跨午夜前第 1 次撞限額應排程成功")
        }

        now = makeDate(year: 2026, month: 12, day: 2, hour: 23, minute: 56, second: 30, tz: taipei)
        XCTAssertEqual(wakeStore.tick(), [nightID])
        XCTAssertEqual(wakeStore.record(for: nightID)?.attempts, 1)

        now = makeDate(year: 2026, month: 12, day: 3, hour: 0, minute: 2, second: 0, tz: taipei)
        guard case .scheduled = wakeStore.handleRateLimitEvent(nightEvt, for: nightID) else {
            return XCTFail("跨午夜後同窗再撞應排入第 2 次接續")
        }
        let nightSecond = try XCTUnwrap(wakeStore.record(for: nightID))
        XCTAssertEqual(nightSecond.resetAt, makeDate(year: 2026, month: 12, day: 2, hour: 23, minute: 55, second: 0, tz: taipei))
        XCTAssertEqual(nightSecond.wakeAt, now.addingTimeInterval(QuotaWakeStore.retryDelaySeconds))
    }

    func testWeeklyAndUnparseableLimitClearExistingWakeAtKeepingAttempts() throws {
        let dir = try makeTempDir(prefix: "quotawake-clear-wake-on-unscheduled")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let chiefID = UUID()
        let leadID = UUID()
        var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, second: 0, tz: taipei)
        let storeURL = dir.appendingPathComponent(QuotaWakeStore.defaultFileName)

        let wakeStore = QuotaWakeStore(
            fileURL: storeURL,
            nowProvider: { now },
            defaultTimeZoneProvider: { taipei }
        )
        wakeStore.roleOf = { id in
            if id == chiefID { return .commander }
            if id == leadID { return .areaLead }
            return nil
        }
        wakeStore.preflight = { _ in .ready }
        var delivered: [UUID] = []
        wakeStore.deliver = { id, _ in
            delivered.append(id)
            return true
        }

        // 先建立排程並完成 1 次續做（attempts == 1），再排入第 2 次 wakeAt
        let fiveHourEvt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
        guard case .scheduled = wakeStore.handleRateLimitEvent(fiveHourEvt, for: chiefID),
              case .scheduled = wakeStore.handleRateLimitEvent(fiveHourEvt, for: leadID) else {
            return XCTFail("第 1 次撞限額應排程成功")
        }

        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 51, second: 30, tz: taipei)
        let firstTick = wakeStore.tick()
        XCTAssertEqual(firstTick.count, 1, "多格同時到點依 staggerSeconds 錯開，首次 tick 只送一格")
        now = now.addingTimeInterval(QuotaWakeStore.staggerSeconds)
        let secondTick = wakeStore.tick()
        XCTAssertEqual(secondTick.count, 1, "滿 30 秒錯開間隔後送出第二格")
        XCTAssertEqual(Set(firstTick + secondTick), Set([chiefID, leadID]))
        XCTAssertEqual(wakeStore.record(for: chiefID)?.attempts, 1)
        XCTAssertEqual(wakeStore.record(for: leadID)?.attempts, 1)

        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 53, second: 0, tz: taipei)
        guard case .scheduled = wakeStore.handleRateLimitEvent(fiveHourEvt, for: chiefID),
              case .scheduled = wakeStore.handleRateLimitEvent(fiveHourEvt, for: leadID) else {
            return XCTFail("第 2 次撞限額應排程成功")
        }
        XCTAssertNotNil(wakeStore.record(for: chiefID)?.wakeAt)
        XCTAssertNotNil(wakeStore.record(for: leadID)?.wakeAt)

        // (a) 總指揮收到週上限：必須清掉既有 wakeAt／resetAt，但保留 attempts == 1
        now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 55, second: 0, tz: taipei)
        let weeklyEvt = makeRateLimitEvent(text: "You've hit your weekly limit · resets Dec 5 at 4pm (Asia/Taipei)")
        XCTAssertEqual(wakeStore.handleRateLimitEvent(weeklyEvt, for: chiefID), .weeklyLimitNotified)

        let chiefRecord = try XCTUnwrap(wakeStore.record(for: chiefID))
        XCTAssertNil(chiefRecord.wakeAt, "收到週上限時必須清掉舊的 wakeAt")
        XCTAssertNil(chiefRecord.resetAt, "收到週上限時必須清掉舊的 resetAt")
        XCTAssertEqual(chiefRecord.attempts, 1, "保留既有已送次數")
        XCTAssertFalse(wakeStore.isWaitingForQuotaReset(chiefID, now: now))
        XCTAssertTrue(wakeStore.hasUnscheduledRateLimit(chiefID, now: now))

        // (b) 區長收到無法解析重置時間的限額事件：同樣必須清掉既有 wakeAt／resetAt，並保留 attempts == 1
        let unparseableEvt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets later today")
        XCTAssertEqual(wakeStore.handleRateLimitEvent(unparseableEvt, for: leadID), .unparseableNotified)

        let leadRecord = try XCTUnwrap(wakeStore.record(for: leadID))
        XCTAssertNil(leadRecord.wakeAt, "無法解析重置時間時必須清掉舊的 wakeAt")
        XCTAssertNil(leadRecord.resetAt, "無法解析重置時間時必須清掉舊的 resetAt")
        XCTAssertEqual(leadRecord.attempts, 1, "保留既有已送次數")
        XCTAssertFalse(wakeStore.isWaitingForQuotaReset(leadID, now: now))
        XCTAssertTrue(wakeStore.hasUnscheduledRateLimit(leadID, now: now))

        // 推進超過原本排程時刻（04:03:00）也不得再送出舊排程，且重新讀檔仍維持無排程、次數保留
        delivered.removeAll()
        now = makeDate(year: 2026, month: 12, day: 2, hour: 4, minute: 10, second: 0, tz: taipei)
        XCTAssertTrue(wakeStore.tick().isEmpty)
        XCTAssertTrue(delivered.isEmpty)

        let reloaded = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        XCTAssertNil(reloaded.record(for: chiefID)?.wakeAt)
        XCTAssertEqual(reloaded.record(for: chiefID)?.attempts, 1)
        XCTAssertNil(reloaded.record(for: leadID)?.wakeAt)
        XCTAssertEqual(reloaded.record(for: leadID)?.attempts, 1)
    }

    // MARK: - 15. 每週／帶日期上限與無法解析狀態持久化與清除

    func testWeeklyAndUnparseableLimitPersistAcrossRestartFromEmptyRecord() throws {
        let dir = try makeTempDir(prefix: "quotawake-persist-unscheduled")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
        let storeURL = dir.appendingPathComponent(QuotaWakeStore.defaultFileName)
        let chiefID = UUID()
        let leadID = UUID()

        let store = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        store.roleOf = { id in
            if id == chiefID { return .commander }
            if id == leadID { return .areaLead }
            return nil
        }

        let weeklyEvt = makeRateLimitEvent(text: "You've hit your weekly limit · resets Dec 5 at 4pm (Asia/Taipei)")
        let unparseableEvt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets later today")

        XCTAssertEqual(store.handleRateLimitEvent(weeklyEvt, for: chiefID), .weeklyLimitNotified)
        XCTAssertEqual(store.handleRateLimitEvent(unparseableEvt, for: leadID), .unparseableNotified)

        let chiefRec = try XCTUnwrap(store.record(for: chiefID))
        XCTAssertNil(chiefRec.wakeAt)
        XCTAssertNil(chiefRec.resetAt)
        XCTAssertEqual(chiefRec.attempts, 0)
        XCTAssertEqual(chiefRec.unscheduledLimitKind, .weeklyOrDateLimit)
        XCTAssertFalse(store.isWaitingForQuotaReset(chiefID, now: now))
        XCTAssertTrue(store.hasUnscheduledRateLimit(chiefID, now: now))

        let leadRec = try XCTUnwrap(store.record(for: leadID))
        XCTAssertNil(leadRec.wakeAt)
        XCTAssertNil(leadRec.resetAt)
        XCTAssertEqual(leadRec.attempts, 0)
        XCTAssertEqual(leadRec.unscheduledLimitKind, .unparseable)
        XCTAssertFalse(store.isWaitingForQuotaReset(leadID, now: now))
        XCTAssertTrue(store.hasUnscheduledRateLimit(leadID, now: now))

        let disk = try readQuotaWakeFile(at: storeURL)
        XCTAssertEqual(disk["version"] as? Int, 1)
        let rows = try XCTUnwrap(disk["records"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        let chiefDisk = try XCTUnwrap(rows.first { ($0["conversationID"] as? String)?.lowercased() == chiefID.uuidString.lowercased() })
        XCTAssertEqual(chiefDisk["unscheduledLimitKind"] as? String, "weeklyOrDateLimit")
        XCTAssertNil(chiefDisk["wakeAt"])
        XCTAssertNil(chiefDisk["resetAt"])
        let leadDisk = try XCTUnwrap(rows.first { ($0["conversationID"] as? String)?.lowercased() == leadID.uuidString.lowercased() })
        XCTAssertEqual(leadDisk["unscheduledLimitKind"] as? String, "unparseable")
        XCTAssertNil(leadDisk["wakeAt"])
        XCTAssertNil(leadDisk["resetAt"])

        // 模擬重開 App：用同一份 quota-wakes.json 重建 store
        now = now.addingTimeInterval(2 * 3600)
        let reopened = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
        reopened.roleOf = store.roleOf
        reopened.preflight = { _ in .ready }
        var deliveredCount = 0
        reopened.deliver = { _, _ in deliveredCount += 1; return true }

        XCTAssertFalse(reopened.isWaitingForQuotaReset(chiefID, now: now))
        XCTAssertTrue(reopened.hasUnscheduledRateLimit(chiefID, now: now))
        XCTAssertEqual(reopened.record(for: chiefID)?.unscheduledLimitKind, .weeklyOrDateLimit)

        XCTAssertFalse(reopened.isWaitingForQuotaReset(leadID, now: now))
        XCTAssertTrue(reopened.hasUnscheduledRateLimit(leadID, now: now))
        XCTAssertEqual(reopened.record(for: leadID)?.unscheduledLimitKind, .unparseable)

        XCTAssertTrue(reopened.tick().isEmpty)
        XCTAssertEqual(deliveredCount, 0)
    }

    func testPersistedUnscheduledLimitClearedByNormalTurnCancelAndSchedulableLimit() throws {
        let dir = try makeTempDir(prefix: "quotawake-clear-persisted-unscheduled")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let fiveHourEvt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
        let weeklyEvt = makeRateLimitEvent(text: "You've hit your weekly limit · resets Dec 5 at 4pm (Asia/Taipei)")
        let unparseableEvt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets later today")

        // (A) 正常完成回合（clearUnscheduledRateLimit）：清掉磁碟與記憶體中的未排程狀態，保留 attempts
        do {
            let url = dir.appendingPathComponent("a-normal-turn.json")
            let idA = UUID()
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == idA ? .commander : nil }
            store.preflight = { _ in .ready }
            store.deliver = { _, _ in true }

            if case .scheduled = store.handleRateLimitEvent(fiveHourEvt, for: idA) {} else {
                XCTFail("應先建立 5 小時排程")
            }
            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 51, second: 30, tz: taipei)
            XCTAssertEqual(store.tick(), [idA])
            XCTAssertEqual(store.record(for: idA)?.attempts, 1)

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 55, tz: taipei)
            XCTAssertEqual(store.handleRateLimitEvent(weeklyEvt, for: idA), .weeklyLimitNotified)

            let reopenedBeforeClear = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            XCTAssertTrue(reopenedBeforeClear.hasUnscheduledRateLimit(idA))
            XCTAssertEqual(reopenedBeforeClear.record(for: idA)?.attempts, 1)

            reopenedBeforeClear.clearUnscheduledRateLimit(for: idA)
            XCTAssertFalse(reopenedBeforeClear.hasUnscheduledRateLimit(idA))
            XCTAssertNil(reopenedBeforeClear.record(for: idA)?.unscheduledLimitKind)
            XCTAssertEqual(reopenedBeforeClear.record(for: idA)?.attempts, 1)

            let reopenedAfterClear = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            XCTAssertFalse(reopenedAfterClear.hasUnscheduledRateLimit(idA))
            XCTAssertNil(reopenedAfterClear.record(for: idA)?.unscheduledLimitKind)
            XCTAssertEqual(reopenedAfterClear.record(for: idA)?.attempts, 1)
        }

        // (B) cancelScheduledWakeKeepingAttempts：即使沒有 wakeAt／resetAt 也要清掉未排程狀態，保留 attempts
        do {
            let url = dir.appendingPathComponent("b-cancel-keep-attempts.json")
            let idB = UUID()
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == idB ? .areaLead : nil }
            store.preflight = { _ in .ready }
            store.deliver = { _, _ in true }

            if case .scheduled = store.handleRateLimitEvent(fiveHourEvt, for: idB) {} else {
                XCTFail("應先建立 5 小時排程")
            }
            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 51, second: 30, tz: taipei)
            XCTAssertEqual(store.tick(), [idB])
            XCTAssertEqual(store.record(for: idB)?.attempts, 1)

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 55, tz: taipei)
            XCTAssertEqual(store.handleRateLimitEvent(unparseableEvt, for: idB), .unparseableNotified)
            XCTAssertNil(store.record(for: idB)?.wakeAt)
            XCTAssertNil(store.record(for: idB)?.resetAt)

            let reopenedBeforeCancel = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            XCTAssertTrue(reopenedBeforeCancel.hasUnscheduledRateLimit(idB))
            XCTAssertEqual(reopenedBeforeCancel.record(for: idB)?.attempts, 1)

            reopenedBeforeCancel.cancelScheduledWakeKeepingAttempts(for: idB, reason: "收到跨聊天室訊息")
            XCTAssertFalse(reopenedBeforeCancel.hasUnscheduledRateLimit(idB))
            XCTAssertNil(reopenedBeforeCancel.record(for: idB)?.unscheduledLimitKind)
            XCTAssertEqual(reopenedBeforeCancel.record(for: idB)?.attempts, 1)

            let reopenedAfterCancel = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            XCTAssertFalse(reopenedAfterCancel.hasUnscheduledRateLimit(idB))
            XCTAssertNil(reopenedAfterCancel.record(for: idB)?.unscheduledLimitKind)
            XCTAssertEqual(reopenedAfterCancel.record(for: idB)?.attempts, 1)
        }

        // (C) cancelAndReset：移除整筆紀錄且重開不復活
        do {
            let url = dir.appendingPathComponent("c-cancel-and-reset.json")
            let idC = UUID()
            let now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == idC ? .commander : nil }

            XCTAssertEqual(store.handleRateLimitEvent(weeklyEvt, for: idC), .weeklyLimitNotified)
            let reopenedBeforeReset = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            XCTAssertTrue(reopenedBeforeReset.hasUnscheduledRateLimit(idC))

            reopenedBeforeReset.cancelAndReset(for: idC, reason: "使用者送出訊息")
            XCTAssertNil(reopenedBeforeReset.record(for: idC))
            XCTAssertFalse(reopenedBeforeReset.hasUnscheduledRateLimit(idC))

            let reopenedAfterReset = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            XCTAssertNil(reopenedAfterReset.record(for: idC))
            XCTAssertFalse(reopenedAfterReset.hasUnscheduledRateLimit(idC))
        }

        // (D) 之後收到可排程的 5 小時上限：覆蓋為有效排程並清掉未排程狀態，送出後重開仍為 false
        do {
            let url = dir.appendingPathComponent("d-subsequent-schedulable.json")
            let idD = UUID()
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == idD ? .commander : nil }

            XCTAssertEqual(store.handleRateLimitEvent(unparseableEvt, for: idD), .unparseableNotified)
            let reopened1 = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            XCTAssertTrue(reopened1.hasUnscheduledRateLimit(idD))
            reopened1.roleOf = { $0 == idD ? .commander : nil }

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 10, tz: taipei)
            let schedulableEvt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 5:00am (Asia/Taipei)")
            if case .scheduled = reopened1.handleRateLimitEvent(schedulableEvt, for: idD) {} else {
                XCTFail("之後收到可排程 5 小時上限應轉為已排程")
            }
            XCTAssertTrue(reopened1.isWaitingForQuotaReset(idD, now: now))
            XCTAssertFalse(reopened1.hasUnscheduledRateLimit(idD, now: now))
            XCTAssertNil(reopened1.record(for: idD)?.unscheduledLimitKind)

            now = makeDate(year: 2026, month: 12, day: 2, hour: 5, minute: 1, second: 30, tz: taipei)
            let reopened2 = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            reopened2.roleOf = { $0 == idD ? .commander : nil }
            reopened2.preflight = { _ in .ready }
            reopened2.deliver = { _, _ in true }
            XCTAssertTrue(reopened2.isWaitingForQuotaReset(idD, now: now))
            XCTAssertFalse(reopened2.hasUnscheduledRateLimit(idD, now: now))
            XCTAssertNil(reopened2.record(for: idD)?.unscheduledLimitKind)

            XCTAssertEqual(reopened2.tick(), [idD])
            XCTAssertFalse(reopened2.hasUnscheduledRateLimit(idD, now: now))

            let reopened3 = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            XCTAssertFalse(reopened3.hasUnscheduledRateLimit(idD, now: now))
            XCTAssertNil(reopened3.record(for: idD)?.unscheduledLimitKind)
            XCTAssertEqual(reopened3.record(for: idD)?.attempts, 1)
        }
    }

    func testLegacyQuotaWakeJSONWithoutUnscheduledLimitKindLoadsCleanly() throws {
        let dir = try makeTempDir(prefix: "quotawake-legacy-json")
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: utc)
        let storeURL = dir.appendingPathComponent(QuotaWakeStore.defaultFileName)
        let scheduledID = UUID()
        let idleID = UUID()

        let legacyJSON = """
        {
          "version": 1,
          "records": [
            {
              "conversationID": "\(scheduledID.uuidString)",
              "role": "commander",
              "resetAt": "2026-12-02T03:50:00Z",
              "wakeAt": "2026-12-02T03:51:30Z",
              "attempts": 0,
              "lastHitAt": "2026-12-02T03:00:00Z"
            },
            {
              "conversationID": "\(idleID.uuidString)",
              "role": "areaLead",
              "attempts": 1,
              "lastAttemptAt": "2026-12-02T02:00:00Z",
              "lastHitAt": "2026-12-02T01:00:00Z"
            }
          ]
        }
        """
        try Data(legacyJSON.utf8).write(to: storeURL)

        let store = QuotaWakeStore(fileURL: storeURL, nowProvider: { now }, defaultTimeZoneProvider: { utc })
        XCTAssertFalse(store.protectOriginal)
        XCTAssertEqual(store.records.count, 2)

        let scheduledRec = try XCTUnwrap(store.record(for: scheduledID))
        XCTAssertNil(scheduledRec.unscheduledLimitKind)
        XCTAssertTrue(store.isWaitingForQuotaReset(scheduledID, now: now))
        XCTAssertFalse(store.hasUnscheduledRateLimit(scheduledID, now: now))

        let idleRec = try XCTUnwrap(store.record(for: idleID))
        XCTAssertEqual(idleRec.attempts, 1)
        XCTAssertNil(idleRec.unscheduledLimitKind)
        XCTAssertFalse(store.isWaitingForQuotaReset(idleID, now: now))
        XCTAssertFalse(store.hasUnscheduledRateLimit(idleID, now: now))
    }

    func testPersistedUnscheduledLimitWriteFailureAndClearTombstone() throws {
        let dir = try makeTempDir(prefix: "quotawake-unscheduled-write-fail")
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let fiveHourEvt = makeRateLimitEvent(text: "You've hit your 5-hour limit · resets 3:50am (Asia/Taipei)")
        let weeklyEvt = makeRateLimitEvent(text: "You've hit your weekly limit · resets Dec 5 at 4pm (Asia/Taipei)")

        // (A) 寫入未排程限額失敗：記憶體仍視為撞限額且不誤觸發 tick，恢復可寫後 tick 同步落盤
        do {
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let url = dir.appendingPathComponent("a-write-fail.json")
            let idA = UUID()
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == idA ? .commander : nil }
            store.preflight = { _ in .ready }
            var delivered = 0
            store.deliver = { _, _ in delivered += 1; return true }
            store.writeOverride = { _, _ in false }

            XCTAssertEqual(store.handleRateLimitEvent(weeklyEvt, for: idA), .weeklyLimitNotified)
            XCTAssertTrue(store.hasUnscheduledRateLimit(idA, now: now))
            XCTAssertTrue(store.unsaved)

            store.writeOverride = nil
            now = now.addingTimeInterval(3600)
            XCTAssertTrue(store.tick().isEmpty)
            XCTAssertEqual(delivered, 0)
            XCTAssertFalse(store.unsaved)

            let reopened = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            XCTAssertTrue(reopened.hasUnscheduledRateLimit(idA, now: now))
            XCTAssertEqual(reopened.record(for: idA)?.unscheduledLimitKind, .weeklyOrDateLimit)
        }

        // (B) 清除已持久化未排程狀態時主檔寫入失敗但旁路作廢檔成功：重開不可復活，恢復可寫後完成同步
        do {
            var now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 0, tz: taipei)
            let url = dir.appendingPathComponent("b-clear-write-fail.json")
            let idB = UUID()
            let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            store.roleOf = { $0 == idB ? .commander : nil }
            store.preflight = { _ in .ready }
            store.deliver = { _, _ in true }

            if case .scheduled = store.handleRateLimitEvent(fiveHourEvt, for: idB) {} else {
                XCTFail("應先建立 5 小時排程")
            }
            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 51, second: 30, tz: taipei)
            XCTAssertEqual(store.tick(), [idB])
            XCTAssertEqual(store.record(for: idB)?.attempts, 1)

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 55, tz: taipei)
            XCTAssertEqual(store.handleRateLimitEvent(weeklyEvt, for: idB), .weeklyLimitNotified)

            let cancelledURL = store.cancelledFileURL
            store.writeOverride = { data, targetURL in
                if targetURL == cancelledURL {
                    do {
                        try data.write(to: targetURL, options: .atomic)
                        return true
                    } catch {
                        return false
                    }
                }
                return false
            }

            now = makeDate(year: 2026, month: 12, day: 2, hour: 3, minute: 56, tz: taipei)
            store.clearUnscheduledRateLimit(for: idB)
            XCTAssertFalse(store.hasUnscheduledRateLimit(idB, now: now))
            XCTAssertNil(store.record(for: idB)?.unscheduledLimitKind)
            XCTAssertEqual(store.record(for: idB)?.attempts, 1)
            XCTAssertTrue(store.unsaved)
            XCTAssertTrue(FileManager.default.fileExists(atPath: cancelledURL.path))

            let reopened = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            XCTAssertFalse(reopened.hasUnscheduledRateLimit(idB, now: now))
            XCTAssertNil(reopened.record(for: idB)?.unscheduledLimitKind)
            XCTAssertEqual(reopened.record(for: idB)?.attempts, 1)
            XCTAssertTrue(reopened.unsaved)

            XCTAssertTrue(reopened.tick().isEmpty)
            XCTAssertFalse(reopened.unsaved)
            XCTAssertFalse(FileManager.default.fileExists(atPath: cancelledURL.path))

            let reopenedSynced = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { taipei })
            XCTAssertFalse(reopenedSynced.hasUnscheduledRateLimit(idB, now: now))
            XCTAssertNil(reopenedSynced.record(for: idB)?.unscheduledLimitKind)
            XCTAssertEqual(reopenedSynced.record(for: idB)?.attempts, 1)
        }
    }
}

extension QuotaWakeTests {
    func testDailyBudgetAllowsBothSourcesAtSwitchLimit() throws {
        guard let state = ClaudeTestRoots.state, ChatSession.testClaude != nil else {
            throw XCTSkip("請用 run-quota.sh 提供隔離目錄與假 CLI")
        }
        try ClaudeTestRoots.preflight()
        let dir = state.appendingPathComponent(UUID().uuidString)
        let store = Store(directory: dir)
        let project = Project(name: "test", path: dir.path)
        store.projects = [project]
        let account = try ClaudeEnvironment.create(name: "backup")
        store.claudeAccounts = [account]
        var c = Conversation(projectID: project.id, title: "test")
        c.permissionMode = "default"
        c.order = 0 // 固定測試格順序，避免非同步補排序影響切換前後的整筆比對。
        c.claudeFallbackID = account.id
        c.fallbackDaily = true
        c.automaticMoves = Array(repeating: Date(), count: 4)
        store.conversations = [c]
        XCTAssertTrue(store.saveNow())
        let a = ClaudeSessions.home
        try Data().write(to: dir.appendingPathComponent("manual"))
        try Data().write(to: a.appendingPathComponent("ready"))
        let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let theme = Theme(font: font, boldFont: font, lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark)
        let workspace = Workspace(store: store, theme: theme)
        let pane = try XCTUnwrap(workspace.pane(for: c) as? ChatPane)
        let chat = pane.session
        defer { chat.terminate() }
        let url = try store.accountTranscript(c)
        let reset = Date().addingTimeInterval(150000)
        func budget(_ used: Int) {
            ClaudeAccountUsage.shared.beginDefault()([
                ClaudeUsageWindow(name: "week (all models)", usedPercent: used, resetAt: reset, sourceTimeZone: nil),
                ClaudeUsageWindow(name: "session", usedPercent: 0, resetAt: nil, sourceTimeZone: nil)
            ])
        }
        defer { ClaudeAccountUsage.shared.invalidate(nil) }
        budget(30)
        pane.checkMaxQuota()
        let week = try XCTUnwrap(ClaudeAccountUsage.shared.snapshot(for: nil).window(.weekly))
        XCTAssertEqual(UsageLog.weeklyIncrease(week, now: Date()), 0)
        for marker in ["manual-budget", "auto-budget"] {
            budget(45)
            let snapshot = ClaudeAccountUsage.shared.snapshot(for: nil)
            XCTAssertTrue(pane.reachedBudget(c, snapshot, now: Date()))
            XCTAssertFalse(pane.reachedBudget(c, snapshot, now: Date().addingTimeInterval(1801)))
            XCTAssertTrue(marker == "manual-budget" ? pane.sendText(marker) : pane.sendAutomatedText(marker, source: "test"))
            let end = Date().addingTimeInterval(8)
            while Date() < end {
                if chat.status == .idle && !chat.hasUnacknowledgedInput &&
                    (try? String(contentsOf: url).contains(marker)) == true { break }
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            XCTAssertTrue(try String(contentsOf: url).contains(marker))
            XCTAssertNil(chat.claudeAccountID)
        }
    }

    func testDailyBudgetAfterDowntime() throws {
        guard let state = ClaudeTestRoots.state else { throw XCTSkip("需隔離設定") }
        try ClaudeTestRoots.preflight()
        UsageLog.flushForTesting()
        let file = state.appendingPathComponent("usage-log.jsonl")
        let iso = ISO8601DateFormatter()
        let day = Calendar.current.startOfDay(for: Date())
        let now = day.addingTimeInterval(36000)
        for (i, offset) in [-172800, -7201, -7200, 60].enumerated() {
            // 每筆代表不同週期。真實的週窗相差數天；120 秒內視為同一窗（/usage 只印到分鐘，前後讀到會差一分鐘）。
            let reset = day.addingTimeInterval(Double(400000 + i * 3600))
            let row: [String: Any] = ["pool": "Claude Code · " + L("每週"), "remaining": 70,
                "timestamp": iso.string(from: day.addingTimeInterval(Double(offset))), "resetAt": iso.string(from: reset)]
            var data = try JSONSerialization.data(withJSONObject: row)
            data.append(10)
            if !FileManager.default.fileExists(atPath: file.path) { try Data().write(to: file) }
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            try handle.close()
            let window = ClaudeUsageWindow(name: "week (all models)", usedPercent: 45, resetAt: reset, sourceTimeZone: nil)
            XCTAssertEqual(UsageLog.weeklyIncrease(window, now: now), offset < -7200 ? 0 : 15)
        }
    }

    func testManualTransfer() throws {
        guard let state = ClaudeTestRoots.state, ChatSession.testClaude != nil else {
            throw XCTSkip("請用 run-quota.sh 提供隔離目錄與假 CLI")
        }
        try ClaudeTestRoots.preflight()
        let dir = state.appendingPathComponent(UUID().uuidString)
        let store = Store(directory: dir)
        let project = Project(name: "test", path: dir.path)
        store.projects = [project]
        let account = try ClaudeEnvironment.create(name: "backup")
        store.claudeAccounts = [account]
        var c = Conversation(projectID: project.id, title: "test")
        c.permissionMode = "default"
        c.order = 0 // 固定測試格順序，避免非同步補排序影響切換前後的整筆比對。
        c.claudeFallbackID = account.id
        store.conversations = [c]
        XCTAssertTrue(store.saveNow())
        let fm = FileManager.default
        let a = ClaudeSessions.home
        let b = URL(fileURLWithPath: account.configDirectory)
        try Data().write(to: dir.appendingPathComponent("manual"))
        try Data().write(to: a.appendingPathComponent("ready"))
        let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let theme = Theme(font: font, boldFont: font, lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark)
        let workspace = Workspace(store: store, theme: theme)
        let pane = try XCTUnwrap(workspace.pane(for: c) as? ChatPane)
        let chat = pane.session
        defer { chat.terminate() }
        let manager = store.claudeAccountManager
        let sid = c.claudeSession
        let original = try store.accountTranscript(c)
        let other = ClaudeEnvironment.transcript(sid, root: b.path, cwd: dir.path)
        let stateFile = dir.appendingPathComponent("state.json")
        func waitFor(_ done: () -> Bool) throws {
            let end = Date().addingTimeInterval(8)
            while !done() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            if !done() { throw ClaudeBlock("等待假 CLI 或切換逾時") }
        }
        func send(_ marker: String, _ url: URL) throws {
            XCTAssertTrue(pane.sendText(marker))
            try waitFor { chat.status == .idle && !chat.hasUnacknowledgedInput &&
                (try? String(contentsOf: url).contains(marker)) == true }
        }
        func history(_ url: URL) throws -> [String: Data] {
            let folder = url.deletingLastPathComponent()
            guard fm.fileExists(atPath: folder.path) else { return [:] }
            return try Dictionary(uniqueKeysWithValues: fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(url.lastPathComponent) }
                .map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        }
        func transfer(_ target: UUID?, cancel: Bool = false, fail: Bool = false, line: UInt = #line) throws {
            let before = try [history(original), history(other)]
            let binding = store.conversation(c.id)
            let disk = try Data(contentsOf: stateFile)
            let sent = [a,b].map { try? Data(contentsOf: $0.appendingPathComponent("sent")) }
            var finished = false, message: String?, confirmed = false
            pane.switchClaudeHistory(to: target, confirm: { label in
                confirmed = true
                XCTAssertEqual(label, target == nil ? "預設" : "backup")
                return !cancel
            }, completion: { message = $0; finished = true })
            try waitFor { finished }
            XCTAssertEqual([a,b].map { try? Data(contentsOf: $0.appendingPathComponent("sent")) }, sent, line: line)
            if fail || cancel {
                XCTAssertEqual(message != nil, fail, line: line)
                if cancel { XCTAssertTrue(confirmed) }
                XCTAssertEqual(try [history(original), history(other)], before, line: line)
                XCTAssertEqual(store.conversation(c.id), binding, line: line)
                XCTAssertEqual(chat.claudeAccountID, binding?.claudeAccountID, line: line)
                XCTAssertEqual(try Data(contentsOf: stateFile), disk, line: line)
            } else {
                XCTAssertNil(message, line: line)
                XCTAssertTrue(confirmed, line: line)
                XCTAssertEqual(chat.claudeAccountID, target, line: line)
                let saved = try XCTUnwrap(Store(directory: dir).conversation(c.id))
                XCTAssertEqual(saved.claudeAccountID, target, line: line)
                XCTAssertEqual(saved.claudeSession, sid)
                XCTAssertNil(saved.claudeFallbackID)
                XCTAssertEqual(try Data(contentsOf: other), try Data(contentsOf: original))
            }
        }
        func keyboardDuringTurn(_ url: URL, extra: Bool) throws {
            let window = WindowLayout(name: "test", root: .leaf(c.id), focused: c.id)
            let layout = SessionLayout(name: "test", windows: [window], current: window.id)
            store.sessions = [layout]
            store.currentSession = layout.id
            XCTAssertTrue(pane.sendText("hold-for-keyboard"))
            try waitFor { chat.status == .working && !chat.hasUnacknowledgedInput }
            func count() -> Int {
                RunningActivitySummary.activeChatCount(RunningActivitySummary.visibleChatIDs(store), store: store)
            }
            XCTAssertEqual(count(), 1)
            if extra {
                store.sessions = []
                XCTAssertEqual(count(), 1)
                XCTAssertEqual(RunningActivitySummary.ownEntries(store: store).filter { $0.conversationID == c.id }.count, 1)
                store.sessions = [layout]
                store.currentSession = layout.id
                XCTAssertEqual(count(), 1)
            }
            let marker = extra ? "keyboard-B" : "keyboard-A"
            pane.inputBar.setDraft(marker)
            pane.inputBar.triggerKeyGuardKeyboardSendForTest()
            try waitFor { chat.status == .idle && !chat.hasUnacknowledgedInput &&
                (try? String(contentsOf: url).contains(marker)) == true }
            XCTAssertEqual(count(), 0)
        }
        try send("round-A1", original)
        try keyboardDuringTurn(original, extra: false)
        let first = try Data(contentsOf: original)
        try transfer(account.id, cancel: true)
        try transfer(account.id, fail: true) // 未登入
        try Data().write(to: b.appendingPathComponent("ready"))
        manager.scheduled = { _ in true }
        try transfer(account.id, fail: true)
        manager.scheduled = { _ in false }
        let box = OutboxPersistence(directory: dir, conversationID: c.id)
        _ = try box.append(id: "queued", text: "test", wireText: "test", quotes: [], filePaths: [], images: [], transcriptURLs: [])
        try transfer(account.id, fail: true)
        try box.remove(ids: ["queued"])
        chat.processClaudeEvent(line: "", event: ["type":"assistant"])
        XCTAssertEqual(chat.status, .working)
        try transfer(account.id, fail: true)
        chat.processClaudeEvent(line: "", event: ["type":"control_request", "request_id":"req", "request":["subtype":"can_use_tool"]])
        XCTAssertTrue(chat.hasPendingPermission)
        try transfer(account.id, fail: true)
        chat.processClaudeEvent(line: "", event: ["type":"result"])
        let registration = b.appendingPathComponent("sessions/external.json")
        try fm.createDirectory(at: registration.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["sessionId":sid.uuidString, "pid": getpid()]).write(to: registration)
        try transfer(account.id, fail: true)
        try fm.moveItem(at: registration, to: dir.appendingPathComponent("old-registration"))
        try transfer(account.id)
        try send("round-B", other)
        try keyboardDuringTurn(other, extra: true)
        let second = try Data(contentsOf: other)
        XCTAssertEqual(try Data(contentsOf: original), first)
        // 強制 Store.saveNow 的暫存檔建立失敗，核對已改名的舊檔被還原。
        try fm.createDirectory(at: stateFile.appendingPathExtension("tmp-\(getpid())"), withIntermediateDirectories: false)
        try transfer(nil, fail: true)
        // 目標檔為硬連結時必須拒絕，兩份紀錄都不能動。
        let link = dir.appendingPathComponent("unsafe")
        try fm.linkItem(at: original, to: link)
        try transfer(nil, fail: true)
        try fm.removeItem(at: link)
        try transfer(nil)
        XCTAssertEqual(try history(original).filter { $0.key.hasPrefix(original.lastPathComponent + ".bak-") }.map(\.value), [first])
        try send("round-A2", original)
        let final = try String(contentsOf: original)
        for marker in ["round-A1","round-B","round-A2"] { XCTAssertTrue(final.contains(marker)) }
        XCTAssertEqual(try Data(contentsOf: other), second)
        let uuid = sid.uuidString.lowercased()
        XCTAssertTrue(try String(contentsOf: a.appendingPathComponent("launches")).hasSuffix("--session-id \(uuid)\n--resume \(uuid)\n"))
        XCTAssertEqual(try String(contentsOf: b.appendingPathComponent("launches")), "--resume \(uuid)\n")
    }
}

extension QuotaWakeTests {
    func testMaxTripRules() {
        let now = Date()
        var c = Conversation(projectID: UUID(), title: "fixture")
        let id = UUID()
        XCTAssertFalse(c.permits(.five))
        XCTAssertFalse(c.permits(.weekly))
        c.claudeFallbackID = id
        XCTAssertTrue(c.permits(.weekly))
        c.fallbackWeekly = false
        XCTAssertFalse(c.permits(.five))
        XCTAssertFalse(c.permits(.weekly))
        XCTAssertFalse(c.permits(.daily))
        c.claudeFallbackID = nil
        c.claudeAccountID = id
        func usage(_ used: Int = 0, _ age: Double = 0) -> ClaudeUsageSnapshot {
            ClaudeUsageSnapshot(windows: ["session","week (all models)"].map {
                ClaudeUsageWindow(name: $0, usedPercent: used, resetAt: now.addingTimeInterval(3600), sourceTimeZone: nil)
            }, readAt: now.addingTimeInterval(-age), error: nil, isLoading: false, isStale: false)
        }
        XCTAssertFalse(c.canReturn(now, usage: usage(), overBudget: false))
        XCTAssertNotNil(usage(0, 301).available(now, reserve: 25))
        XCTAssertNil(usage(75).available(now, reserve: 25))
        XCTAssertNotNil(usage(76).available(now, reserve: 25))
        func trip(_ age: Double, _ reset: Double) -> MaxTrip {
            MaxTrip(target: id, session: c.claudeSession, window: .five,
                    left: now.addingTimeInterval(-age), reset: now.addingTimeInterval(reset))
        }
        c.maxTrip = trip(1799, -5)
        XCTAssertFalse(c.canReturn(now, usage: usage(), overBudget: false))
        // 12/22 改規則：官方的額外重置會讓用量提早歸零，但原訂重置時間不變。以前一律等到原訂時間，
        // 會白花好幾天備援帳號的額度，所以讀到明確歸零就能提早切回；沒有歸零的證據仍要等。
        c.maxTrip = trip(1800, 10)
        XCTAssertTrue(c.canReturn(now, usage: usage(), overBudget: false))
        XCTAssertFalse(c.canReturn(now, usage: usage(60), overBudget: false), "剩 40% 但沒有歸零的證據，仍要等原訂重置")
        c.maxTrip?.used = 65
        XCTAssertFalse(c.canReturn(now, usage: usage(60), overBudget: false), "限額事件早於讀數、用量只差幾點，不算歸零")
        XCTAssertTrue(c.canReturn(now, usage: usage(5), overBudget: false))
        c.maxTrip?.used = 100
        XCTAssertFalse(c.canReturn(now, usage: usage(76), overBudget: false), "提早切回要兩窗都剩 25% 以上")
        c.maxTrip = trip(1800, -10)
        XCTAssertFalse(c.canReturn(now, usage: usage(0, 20), overBudget: false))
        XCTAssertFalse(c.canReturn(now, usage: usage(100), overBudget: false))
        c.fallbackDaily = true
        XCTAssertFalse(c.canReturn(now, usage: usage(), overBudget: true))
        XCTAssertTrue(c.canReturn(now, usage: usage(), overBudget: false))
        for _ in 0..<4 { XCTAssertFalse(c.atSwitchLimit(now)); c.noteMove(now) }
        XCTAssertFalse(c.canReturn(now, usage: usage(), overBudget: false))
        XCTAssertTrue(c.atSwitchLimit(now))
        XCTAssertFalse(c.atSwitchLimit(Calendar.current.date(byAdding: .day, value: 1, to: now)!))
    }
}
