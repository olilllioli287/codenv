import AppKit
import Combine
import Foundation
import SwiftUI
import XCTest
@testable import Workbench

final class ClaudeAccountUsageCardTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        EventLog.testSink = nil
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codenv-usagecard-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeFakeCLI(in dir: URL, name: String = "fake-claude", script: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    private func waitUntilIdle(_ usage: ClaudeAccountUsage, accountID: UUID, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while usage.snapshot(for: accountID).isLoading && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(usage.snapshot(for: accountID).isLoading, "等待額外帳號用量查詢結束逾時")
    }

    /// 遞迴從 SwiftUI View 結構取出所有 Text 字串（純記憶體 Mirror，不開任何視窗或 App）。
    private func collectTexts(from value: Any, depth: Int = 0) -> [String] {
        guard depth < 40 else { return [] }
        if let text = value as? Text {
            return extractStringFromText(text)
        }
        var out: [String] = []
        let mirror = Mirror(reflecting: value)
        for child in mirror.children {
            out.append(contentsOf: collectTexts(from: child.value, depth: depth + 1))
        }
        return out
    }

    private func extractStringFromText(_ text: Text) -> [String] {
        var found: [String] = []
        func walk(_ v: Any, _ d: Int) {
            guard d < 12 else { return }
            if let s = v as? String {
                found.append(s)
                return
            }
            for child in Mirror(reflecting: v).children {
                walk(child.value, d + 1)
            }
        }
        walk(text, 0)
        return found
    }

    /// 掛載單一既有 `ClaudeExtraAccountUsageCard` 到畫面外 `NSHostingView`，不重建卡片即可驗證 SwiftUI 是否因通知而重算。
    @MainActor
    private final class MountedCardHarness {
        private final class StateBox {
            var latest: ClaudeAccountUsageCardRenderState?
            var changeCount = 0
        }

        private let box = StateBox()
        private let window: NSWindow
        private let host: NSHostingView<AnyView>

        var latest: ClaudeAccountUsageCardRenderState? { box.latest }
        var changeCount: Int { box.changeCount }

        init(row: ClaudeAccountManager.Row, usage: ClaudeAccountUsage) {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let box = self.box
            let accountID = row.id
            let root = AnyView(
                ClaudeExtraAccountUsageCard(row: row, usage: usage)
                    .environment(\.uiScale, 1)
                    .environment(\.colorScheme, .dark)
                    .onPreferenceChange(ClaudeAccountUsageCardRenderPreferenceKey.self) { states in
                        if let state = states[accountID] {
                            box.latest = state
                            box.changeCount += 1
                        }
                    }
            )
            let host = NSHostingView(rootView: root)
            let window = NSWindow(
                contentRect: NSRect(x: -20000, y: -20000, width: 320, height: 320),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.frame = NSRect(x: 0, y: 0, width: 320, height: 320)
            self.window = window
            self.host = host
            pump()
        }

        func pump(duration: TimeInterval = 0.08) {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(duration))
            host.layoutSubtreeIfNeeded()
        }

        func waitUntil(timeout: TimeInterval = 1.5, _ predicate: (ClaudeAccountUsageCardRenderState?) -> Bool) {
            let deadline = Date().addingTimeInterval(timeout)
            while !predicate(box.latest) && Date() < deadline {
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            host.layoutSubtreeIfNeeded()
        }

        func teardown() {
            window.contentView = nil
            window.close()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    // MARK: - 問題 1：顯示層分開「更新失敗」與「資料過舊」，切帳邏輯維持不變

    @MainActor
    func testRecentRefreshFailureUnder300sDoesNotShowExpiredInCardOrFormatting() throws {
        let dir = try makeTempDir("fresh-fail")
        let modeFile = dir.appendingPathComponent("mode")
        let cli = try makeFakeCLI(in: dir, script: """
        #!/bin/sh
        mode=$(cat "\(modeFile.path)")
        if [ "$mode" = "ok" ]; then
            echo "Current session: 10% used · resets Jan 15 at 11:00am (UTC)"
            echo "Current week (all models): 85% used · resets Jan 18 at 8:00am (UTC)"
            exit 0
        fi
        exit 1
        """)

        let utc = TimeZone(identifier: "UTC")!
        var clock = ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z")!
        let accountID = UUID(uuidString: "11223344-5566-4777-8888-99AABBCCDDEE")!
        var logged: [(String, String)] = []
        let usage = ClaudeAccountUsage(
            now: { clock },
            queryTimeout: 2,
            allowedTestExecutable: cli.path,
            logEvent: { logged.append(($0, $1)) }
        )

        try "ok".write(to: modeFile, atomically: true, encoding: .utf8)
        usage.signedIn(accountID) {
            ClaudeEnvironment(root: dir.path, cwd: dir.path, fingerprint: Data(), executable: cli.path)
        }
        waitUntilIdle(usage, accountID: accountID)

        let fresh = usage.snapshot(for: accountID)
        XCTAssertNil(fresh.error)
        XCTAssertFalse(fresh.isStale)
        XCTAssertFalse(fresh.isDataExpired)
        // 每週剩餘 15% < reserve 25% 屬切帳保留邏輯，這裡測 5 小時未滿保留時用 reserve: 10
        XCTAssertNil(fresh.available(clock, reserve: 10), "成功且未過期時切帳可用")

        // 60 秒後（< 300 秒且未跨重置）手動更新失敗，retryAt 會排到第 360 秒
        clock.addTimeInterval(60)
        try "fail".write(to: modeFile, atomically: true, encoding: .utf8)
        usage.refresh(accountID, manual: true)
        waitUntilIdle(usage, accountID: accountID)

        let failedFresh = usage.snapshot(for: accountID)
        XCTAssertEqual(failedFresh.error, "無法取得")
        XCTAssertTrue(failedFresh.isStale, "切帳／重試判斷維持 isStale == true")
        XCTAssertNotNil(failedFresh.available(clock, reserve: 10), "更新失敗時切帳仍須視為不可用")
        XCTAssertFalse(failedFresh.isDataExpired, "未滿 300 秒且未跨重置時資料本身未過舊")

        let display = ClaudeAccountUsageFormatting.cardDisplayState(for: failedFresh, isSignedIn: true, timeZone: utc)
        XCTAssertFalse(display.showExpiredBadge, "不應掛「已過期」徽章")
        XCTAssertFalse(display.isDimmed, "資料未過舊時不應淡化")
        XCTAssertEqual(display.errorText, L("更新失敗（顯示上次資料）"))
        XCTAssertFalse(display.readAtText.contains("資料已過期"), "不應附「資料已過期」，實際：\(display.readAtText)")

        // 掛載單一既有卡片（不重建）：第 60 秒時維持正常警戒色（綠／紅）且無過期徽章
        let row = ClaudeAccountManager.Row(id: accountID, name: "額外帳號", status: "已登入", blockedReason: nil)
        let harness = MountedCardHarness(row: row, usage: usage)
        defer { harness.teardown() }

        let beforeExpiry = try XCTUnwrap(harness.latest, "既有卡片應完成初始渲染")
        XCTAssertFalse(beforeExpiry.display.showExpiredBadge, "第 60 秒不應掛「已過期」徽章")
        XCTAssertFalse(beforeExpiry.display.isDimmed, "第 60 秒不應淡化")
        XCTAssertEqual(beforeExpiry.display.errorText, L("更新失敗（顯示上次資料）"))
        XCTAssertFalse(beforeExpiry.display.readAtText.contains("資料已過期"))
        XCTAssertEqual(beforeExpiry.windowBarColors, [.green, .red], "未過期時應顯示正常綠／紅警戒色")

        let windowTexts = failedFresh.windows.flatMap { window in
            collectTexts(from: ClaudeAccountWindowRowView(window: window, dimmed: display.isExpiredWithData, now: clock).body)
        }
        XCTAssertTrue(windowTexts.contains("90%"), "5 小時應顯示剩餘 90%，實際：\(windowTexts)")
        XCTAssertTrue(windowTexts.contains("15%"), "每週應顯示剩餘 15%，實際：\(windowTexts)")
        XCTAssertFalse(windowTexts.contains { $0.contains("已用") }, "窗口列不應再出現「已用」，實際：\(windowTexts)")

        // 保持同一張既有卡片開啟，推進到第 300 秒（仍早於第 360 秒的 retryAt），模擬面板 5 秒輪詢呼叫 refreshAll()
        var changeNotifications = 0
        let sink = usage.objectWillChange.sink { changeNotifications += 1 }
        defer { sink.cancel() }

        clock.addTimeInterval(240)
        usage.refreshAll()
        harness.pump()

        XCTAssertFalse(usage.snapshot(for: accountID).isLoading, "未到第 360 秒退避時間前不應提早重試 CLI")
        XCTAssertEqual(changeNotifications, 1, "跨過 300 秒過期邊界時輪詢應通知畫面重算一次")

        let afterExpiry = try XCTUnwrap(harness.latest)
        XCTAssertTrue(afterExpiry.display.showExpiredBadge, "既有卡片滿 300 秒後應自動顯示「已過期」徽章")
        XCTAssertTrue(afterExpiry.display.isDimmed, "既有卡片滿 300 秒後應自動淡化")
        XCTAssertTrue(afterExpiry.display.readAtText.contains("資料已過期"), "既有卡片底部應切為「資料已過期」，實際：\(afterExpiry.display.readAtText)")
        XCTAssertEqual(afterExpiry.display.errorText, L("更新失敗（顯示上次讀取的舊資料）"))
        XCTAssertEqual(afterExpiry.windowBarColors, [.secondary, .secondary], "過期後不得再以紅／綠警戒色顯示")

        // 之後仍在第 360 秒前繼續輪詢，不應重複洗 objectWillChange
        clock.addTimeInterval(5)
        usage.refreshAll()
        harness.pump()
        XCTAssertEqual(changeNotifications, 1, "已通知過期後同狀態輪詢不應重複觸發重繪")
    }

    @MainActor
    func testExistingMountedCardRecomputesWhenCrossingResetPointUnder300s() throws {
        let dir = try makeTempDir("reset-recompute")
        let modeFile = dir.appendingPathComponent("mode")
        let cli = try makeFakeCLI(in: dir, script: """
        #!/bin/sh
        mode=$(cat "\(modeFile.path)")
        if [ "$mode" = "ok" ]; then
            echo "Current session: 15% used · resets Jan 15 at 8:02am (UTC)"
            echo "Current week (all models): 85% used · resets Jan 18 at 8:00am (UTC)"
            exit 0
        fi
        exit 1
        """)

        var clock = ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z")!
        let accountID = UUID(uuidString: "22334455-6677-4888-9999-AABBCCDDEEFF")!
        let usage = ClaudeAccountUsage(
            now: { clock },
            queryTimeout: 2,
            allowedTestExecutable: cli.path,
            logEvent: { _, _ in }
        )

        try "ok".write(to: modeFile, atomically: true, encoding: .utf8)
        usage.signedIn(accountID) {
            ClaudeEnvironment(root: dir.path, cwd: dir.path, fingerprint: Data(), executable: cli.path)
        }
        waitUntilIdle(usage, accountID: accountID)

        // 第 110 秒手動更新失敗（未跨 08:02 重置點、未滿 300 秒）
        clock.addTimeInterval(110)
        try "fail".write(to: modeFile, atomically: true, encoding: .utf8)
        usage.refresh(accountID, manual: true)
        waitUntilIdle(usage, accountID: accountID)

        let row = ClaudeAccountManager.Row(id: accountID, name: "重置測試帳號", status: "已登入", blockedReason: nil)
        let harness = MountedCardHarness(row: row, usage: usage)
        defer { harness.teardown() }

        let beforeReset = try XCTUnwrap(harness.latest)
        XCTAssertFalse(beforeReset.display.showExpiredBadge)
        XCTAssertFalse(beforeReset.display.isDimmed)
        XCTAssertEqual(beforeReset.windowBarColors, [.green, .red])
        XCTAssertEqual(beforeReset.windowResetDisplays.map(\.isExpired), [false, false])

        // 推進 15 秒到第 125 秒：跨過 08:02 重置點，但距上次手動刷新僅 15 秒（受 30 秒冷卻阻擋，不啟動 CLI）
        clock.addTimeInterval(15)
        usage.refresh(accountID, manual: true)
        harness.pump()

        XCTAssertFalse(usage.snapshot(for: accountID).isLoading, "30 秒冷卻內不應重啟 CLI")
        let afterReset = try XCTUnwrap(harness.latest)
        XCTAssertTrue(afterReset.display.showExpiredBadge, "既有卡片跨過重置點後應自動顯示「已過期」徽章")
        XCTAssertTrue(afterReset.display.isDimmed, "既有卡片跨過重置點後應自動淡化")
        XCTAssertEqual(afterReset.windowBarColors, [.secondary, .secondary], "跨過重置點後警戒色應轉為淡化次要色")
        XCTAssertEqual(afterReset.windowResetDisplays.map(\.isExpired), [true, false], "已跨重置的 5 小時窗口應標為已重置")
        XCTAssertTrue(afterReset.windowResetDisplays[0].text.contains("已重置"), "實際文字：\(afterReset.windowResetDisplays[0].text)")
    }

    @MainActor
    func testExistingMountedCardAutoExpiresViaTimerWithoutPolling() throws {
        let dir = try makeTempDir("auto-expiry-timer")
        let futureReset = Date().addingTimeInterval(3600)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let fmt = DateFormatter()
        fmt.calendar = cal
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(identifier: "UTC")!
        fmt.amSymbol = "am"
        fmt.pmSymbol = "pm"
        fmt.dateFormat = "MMM d 'at' h:mma"
        let resetText = fmt.string(from: futureReset)

        let cli = try makeFakeCLI(in: dir, script: """
        #!/bin/sh
        echo "Current session: 10% used · resets \(resetText) (UTC)"
        echo "Current week (all models): 90% used · resets \(resetText) (UTC)"
        exit 0
        """)

        let accountID = UUID(uuidString: "33445566-7788-4999-AAAA-BBCCDDEEFF00")!
        let usage = ClaudeAccountUsage(
            now: Date.init,
            queryTimeout: 2,
            expirationInterval: 0.25,
            allowedTestExecutable: cli.path,
            logEvent: { _, _ in }
        )

        usage.signedIn(accountID) {
            ClaudeEnvironment(root: dir.path, cwd: dir.path, fingerprint: Data(), executable: cli.path)
        }
        waitUntilIdle(usage, accountID: accountID)

        let row = ClaudeAccountManager.Row(id: accountID, name: "自動到期帳號", status: "已登入", blockedReason: nil)
        let harness = MountedCardHarness(row: row, usage: usage)
        defer { harness.teardown() }

        let initial = try XCTUnwrap(harness.latest)
        XCTAssertFalse(initial.display.showExpiredBadge)
        XCTAssertFalse(initial.display.isDimmed)
        XCTAssertEqual(initial.windowBarColors, [.green, .red])

        // 不呼叫 refreshAll() / refresh()，僅等待到期計時器自然觸發
        harness.waitUntil(timeout: 2.0) { $0?.display.showExpiredBadge == true }

        let expired = try XCTUnwrap(harness.latest)
        XCTAssertTrue(expired.display.showExpiredBadge, "無輪詢時既有卡片也應在到期後自動顯示「已過期」徽章")
        XCTAssertTrue(expired.display.isDimmed, "無輪詢時既有卡片到期後應自動淡化")
        XCTAssertEqual(expired.windowBarColors, [.secondary, .secondary], "到期後應離開紅／綠警戒色改為淡化次要色")
        XCTAssertTrue(expired.display.readAtText.contains("資料已過期"), expired.display.readAtText)
    }

    func testRefreshFailureOver300sOrPastResetShowsExpired() {
        let utc = TimeZone(identifier: "UTC")!
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = ClaudeAccountUsage(now: { clock })
        let resetAt = clock.addingTimeInterval(120)
        usage.beginDefault()([
            ClaudeUsageWindow(name: "session", usedPercent: 20, resetAt: resetAt, sourceTimeZone: "UTC"),
            ClaudeUsageWindow(name: "week (all models)", usedPercent: 30, resetAt: clock.addingTimeInterval(3 * 86400), sourceTimeZone: "UTC"),
        ])

        // 案例 A：未滿 300 秒（+125s）但 session 窗口已跨過重置點（+120s）
        clock.addTimeInterval(125)
        usage.beginDefault()(nil)
        let crossedResetSnap = usage.snapshot(for: nil)
        XCTAssertTrue(crossedResetSnap.isStale)
        XCTAssertTrue(crossedResetSnap.isDataExpired, "任一窗口跨過重置點時應標示資料過舊")
        let crossedDisplay = ClaudeAccountUsageFormatting.cardDisplayState(for: crossedResetSnap, isSignedIn: true, timeZone: utc)
        XCTAssertTrue(crossedDisplay.showExpiredBadge)
        XCTAssertTrue(crossedDisplay.isDimmed)
        XCTAssertTrue(crossedDisplay.readAtText.contains("資料已過期"), crossedDisplay.readAtText)
        XCTAssertEqual(crossedDisplay.errorText, L("更新失敗（顯示上次讀取的舊資料）"))

        // 案例 B：窗口未重置，但已滿 300 秒
        var clock2 = Date(timeIntervalSince1970: 1_800_000_000)
        let usage2 = ClaudeAccountUsage(now: { clock2 })
        usage2.beginDefault()([
            ClaudeUsageWindow(name: "session", usedPercent: 20, resetAt: clock2.addingTimeInterval(3600), sourceTimeZone: "UTC"),
        ])
        clock2.addTimeInterval(300)
        usage2.beginDefault()(nil)
        let agedSnap = usage2.snapshot(for: nil)
        XCTAssertTrue(agedSnap.isStale)
        XCTAssertTrue(agedSnap.isDataExpired, "滿 300 秒應標示資料過舊")
        let agedDisplay = ClaudeAccountUsageFormatting.cardDisplayState(for: agedSnap, isSignedIn: true, timeZone: utc, compact: true)
        XCTAssertTrue(agedDisplay.showExpiredBadge)
        XCTAssertTrue(agedDisplay.readAtText.contains("資料已過期"))
        XCTAssertEqual(agedDisplay.errorText, L("更新失敗（顯示舊資料）"))

        // 案例 C：從未成功取得過資料且更新失敗 → 不掛「已過期」徽章
        let neverReadSnap = ClaudeUsageSnapshot(windows: [], readAt: nil, error: "無法取得", isLoading: false, isStale: true, isDataExpired: true)
        let neverReadDisplay = ClaudeAccountUsageFormatting.cardDisplayState(for: neverReadSnap, isSignedIn: true, timeZone: utc)
        XCTAssertFalse(neverReadDisplay.showExpiredBadge)
        XCTAssertEqual(neverReadDisplay.readAtText, L("讀取時間：未知"))
        XCTAssertEqual(neverReadDisplay.errorText, L("無法取得"))
    }

    // MARK: - 問題 2：更新失敗寫 EventLog（「用量」類別、6 種失敗種類、去識別化、連續去重）

    func testRefreshFailureLogsAllSixKindsSanitizedViaEventLog() throws {
        let dir = try makeTempDir("six-kinds")
        let modeFile = dir.appendingPathComponent("mode")
        let accountID = UUID(uuidString: "A1B2C3D4-E5F6-4789-ABCD-EF0123456789")!
        let cli = try makeFakeCLI(in: dir, script: """
        #!/bin/sh
        mode=$(cat "\(modeFile.path)")
        case "$mode" in
          timeout)
            /bin/sleep 2
            exit 0
            ;;
          nonzero)
            echo "SECRET_STDOUT_TOKEN email=leak@example.com id=\(accountID.uuidString) path=\(dir.path)"
            echo "SECRET_STDERR_TOKEN /Users/private/secret.txt" >&2
            exit 42
            ;;
          truncated)
            python3 -c 'import sys; sys.stdout.write("A" * 70000)'
            exit 0
            ;;
          parse)
            echo "UNPARSEABLE_SECRET_OUTPUT leak@example.com \(accountID.uuidString)"
            exit 0
            ;;
          *)
            exit 0
            ;;
        esac
        """)
        let missingCLI = dir.appendingPathComponent("does-not-exist-claude")

        var events: [(category: String, message: String)] = []
        let lock = NSLock()
        EventLog.testSink = { cat, msg in
            lock.lock()
            events.append((cat, msg))
            lock.unlock()
        }

        func drainEvents() -> [(category: String, message: String)] {
            lock.lock()
            let copy = events
            events.removeAll()
            lock.unlock()
            return copy
        }

        let baseTime = Date(timeIntervalSince1970: 1_800_000_000)

        // 1. 環境檢查失敗
        do {
            let usage = ClaudeAccountUsage(now: { baseTime }, queryTimeout: 0.3, allowedTestExecutable: cli.path)
            usage.signedIn(accountID) { nil }
            waitUntilIdle(usage, accountID: accountID)
            let batch = drainEvents()
            XCTAssertEqual(batch.count, 1)
            XCTAssertEqual(batch[0].category, "用量")
            XCTAssertTrue(batch[0].message.contains("帳號=A1B2"), batch[0].message)
            XCTAssertTrue(batch[0].message.contains("失敗種類=環境檢查"), batch[0].message)
            XCTAssertTrue(batch[0].message.contains("結束碼=無"), batch[0].message)
            XCTAssertFalse(batch[0].message.contains(accountID.uuidString))
        }

        // 2. 啟動失敗（路徑合規但執行檔不存在）
        do {
            let usage = ClaudeAccountUsage(now: { baseTime }, queryTimeout: 0.3, allowedTestExecutable: missingCLI.path)
            usage.signedIn(accountID) {
                ClaudeEnvironment(root: dir.path, cwd: dir.path, fingerprint: Data(), executable: missingCLI.path)
            }
            waitUntilIdle(usage, accountID: accountID)
            let batch = drainEvents()
            XCTAssertEqual(batch.count, 1)
            XCTAssertEqual(batch[0].category, "用量")
            XCTAssertTrue(batch[0].message.contains("失敗種類=啟動失敗"), batch[0].message)
            XCTAssertTrue(batch[0].message.contains("結束碼=無"), batch[0].message)
            XCTAssertFalse(batch[0].message.contains(missingCLI.path))
        }

        // 3. 逾時
        do {
            try "timeout".write(to: modeFile, atomically: true, encoding: .utf8)
            let usage = ClaudeAccountUsage(now: { baseTime }, queryTimeout: 0.25, allowedTestExecutable: cli.path)
            usage.signedIn(accountID) {
                ClaudeEnvironment(root: dir.path, cwd: dir.path, fingerprint: Data(), executable: cli.path)
            }
            waitUntilIdle(usage, accountID: accountID)
            let batch = drainEvents()
            XCTAssertEqual(batch.count, 1)
            XCTAssertEqual(batch[0].category, "用量")
            XCTAssertTrue(batch[0].message.contains("失敗種類=逾時"), batch[0].message)
            XCTAssertTrue(batch[0].message.contains("結束碼="), batch[0].message)
        }

        // 4. 非零結束（同時驗證不洩漏 stdout/stderr/路徑/email/完整帳號 ID）
        do {
            try "nonzero".write(to: modeFile, atomically: true, encoding: .utf8)
            let usage = ClaudeAccountUsage(now: { baseTime }, queryTimeout: 2, allowedTestExecutable: cli.path)
            usage.signedIn(accountID) {
                ClaudeEnvironment(root: dir.path, cwd: dir.path, fingerprint: Data(), executable: cli.path)
            }
            waitUntilIdle(usage, accountID: accountID)
            let batch = drainEvents()
            XCTAssertEqual(batch.count, 1)
            XCTAssertEqual(batch[0].category, "用量")
            let msg = batch[0].message
            XCTAssertTrue(msg.contains("帳號=A1B2"), msg)
            XCTAssertTrue(msg.contains("失敗種類=非零結束"), msg)
            XCTAssertTrue(msg.contains("結束碼=42"), msg)
            for forbidden in ["SECRET_STDOUT_TOKEN", "SECRET_STDERR_TOKEN", "leak@example.com", dir.path, "/Users/", accountID.uuidString] {
                XCTAssertFalse(msg.contains(forbidden), "事件紀錄不得洩漏 \(forbidden)，實際：\(msg)")
            }
        }

        // 5. 輸出截斷
        do {
            try "truncated".write(to: modeFile, atomically: true, encoding: .utf8)
            let usage = ClaudeAccountUsage(now: { baseTime }, queryTimeout: 2, allowedTestExecutable: cli.path)
            usage.signedIn(accountID) {
                ClaudeEnvironment(root: dir.path, cwd: dir.path, fingerprint: Data(), executable: cli.path)
            }
            waitUntilIdle(usage, accountID: accountID)
            let batch = drainEvents()
            XCTAssertEqual(batch.count, 1)
            XCTAssertEqual(batch[0].category, "用量")
            XCTAssertTrue(batch[0].message.contains("失敗種類=輸出截斷"), batch[0].message)
            XCTAssertTrue(batch[0].message.contains("結束碼=0"), batch[0].message)
        }

        // 6. 解析失敗
        do {
            try "parse".write(to: modeFile, atomically: true, encoding: .utf8)
            let usage = ClaudeAccountUsage(now: { baseTime }, queryTimeout: 2, allowedTestExecutable: cli.path)
            usage.signedIn(accountID) {
                ClaudeEnvironment(root: dir.path, cwd: dir.path, fingerprint: Data(), executable: cli.path)
            }
            waitUntilIdle(usage, accountID: accountID)
            let batch = drainEvents()
            XCTAssertEqual(batch.count, 1)
            XCTAssertEqual(batch[0].category, "用量")
            let msg = batch[0].message
            XCTAssertTrue(msg.contains("失敗種類=解析失敗"), msg)
            XCTAssertTrue(msg.contains("結束碼=0"), msg)
            XCTAssertFalse(msg.contains("UNPARSEABLE_SECRET_OUTPUT"), msg)
            XCTAssertFalse(msg.contains("leak@example.com"), msg)
            XCTAssertFalse(msg.contains(accountID.uuidString), msg)
        }
    }

    func testConsecutiveIdenticalFailureDeduplicatedAndResetsAfterKindChangeOrSuccess() throws {
        let dir = try makeTempDir("dedup")
        let modeFile = dir.appendingPathComponent("mode")
        let cli = try makeFakeCLI(in: dir, script: """
        #!/bin/sh
        mode=$(cat "\(modeFile.path)")
        case "$mode" in
          nonzero) exit 7 ;;
          parse) echo "garbage" ; exit 0 ;;
          ok)
            echo "Current session: 20% used · resets Jan 15 at 11:00am (UTC)"
            echo "Current week (all models): 10% used · resets Jan 18 at 8:00am (UTC)"
            exit 0
            ;;
        esac
        """)

        var clock = ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z")!
        let accountID = UUID(uuidString: "DEADBEEF-1111-4222-8333-444455556666")!
        var events: [(category: String, message: String)] = []
        let usage = ClaudeAccountUsage(
            now: { clock },
            queryTimeout: 2,
            allowedTestExecutable: cli.path,
            logEvent: { events.append(($0, $1)) }
        )

        // 第 1 次：非零結束 → 記錄
        try "nonzero".write(to: modeFile, atomically: true, encoding: .utf8)
        usage.signedIn(accountID) {
            ClaudeEnvironment(root: dir.path, cwd: dir.path, fingerprint: Data(), executable: cli.path)
        }
        waitUntilIdle(usage, accountID: accountID)
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(events[0].message.contains("非零結束"))

        // 第 2 次：同為非零結束 → 去重不重複記
        clock.addTimeInterval(31)
        usage.refresh(accountID, manual: true)
        waitUntilIdle(usage, accountID: accountID)
        XCTAssertEqual(events.count, 1, "同一種失敗連續發生不得重複寫入")

        // 第 3 次：改為解析失敗 → 失敗種類不同，應記一筆
        clock.addTimeInterval(31)
        try "parse".write(to: modeFile, atomically: true, encoding: .utf8)
        usage.refresh(accountID, manual: true)
        waitUntilIdle(usage, accountID: accountID)
        XCTAssertEqual(events.count, 2)
        XCTAssertTrue(events[1].message.contains("解析失敗"))

        // 第 4 次：連續解析失敗 → 去重不重複記
        clock.addTimeInterval(31)
        usage.refresh(accountID, manual: true)
        waitUntilIdle(usage, accountID: accountID)
        XCTAssertEqual(events.count, 2)

        // 第 5 次：成功 → 清除連續失敗去重狀態
        clock.addTimeInterval(31)
        try "ok".write(to: modeFile, atomically: true, encoding: .utf8)
        usage.refresh(accountID, manual: true)
        waitUntilIdle(usage, accountID: accountID)
        XCTAssertEqual(events.count, 2)
        XCTAssertNil(usage.snapshot(for: accountID).error)

        // 第 6 次：成功後再次解析失敗 → 應重新記一筆
        clock.addTimeInterval(31)
        try "parse".write(to: modeFile, atomically: true, encoding: .utf8)
        usage.refresh(accountID, manual: true)
        waitUntilIdle(usage, accountID: accountID)
        XCTAssertEqual(events.count, 3)
        XCTAssertTrue(events[2].message.contains("解析失敗"))
    }

    // MARK: - 問題 3：卡片文字與進度條改為剩餘百分比，警戒色跟著換方向，不改 usedPercent

    func testWindowRowDisplaysRemainingPercentBarDirectionAndAlertThreshold() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let window = ClaudeUsageWindow(
            name: "session",
            usedPercent: 15,
            resetAt: now.addingTimeInterval(3600),
            sourceTimeZone: "Asia/Taipei"
        )
        let row = ClaudeAccountWindowRowView(window: window, dimmed: false, compact: false, now: now)
        let texts = collectTexts(from: row.body)

        XCTAssertTrue(texts.contains("85%"), "應顯示剩餘 85%，實際文字：\(texts)")
        XCTAssertFalse(texts.contains { $0.contains("已用") }, "不應顯示「已用」，實際文字：\(texts)")

        // 剩餘比例與進度條長度方向
        XCTAssertEqual(ClaudeAccountUsageFormatting.remainingPercent(fromUsedPercent: 0), 100)
        XCTAssertEqual(ClaudeAccountUsageFormatting.remainingPercent(fromUsedPercent: 15), 85)
        XCTAssertEqual(ClaudeAccountUsageFormatting.remainingPercent(fromUsedPercent: 80), 20)
        XCTAssertEqual(ClaudeAccountUsageFormatting.remainingPercent(fromUsedPercent: 100), 0)
        XCTAssertEqual(ClaudeAccountUsageFormatting.remainingPercent(fromUsedPercent: -5), 100)
        XCTAssertEqual(ClaudeAccountUsageFormatting.remainingPercent(fromUsedPercent: 130), 0)
        XCTAssertEqual(ClaudeAccountUsageFormatting.remainingPercentText(fromUsedPercent: 15), "85%")
        XCTAssertEqual(ClaudeAccountUsageFormatting.remainingBarFraction(fromUsedPercent: 15), 0.85, accuracy: 1e-6)
        XCTAssertEqual(ClaudeAccountUsageFormatting.remainingBarFraction(fromUsedPercent: 80), 0.20, accuracy: 1e-6)

        // 警戒色門檻：剩餘 <= 20% 紅，> 20% 綠，與 UsageRowView 一致；淡化一律次要色
        XCTAssertEqual(ClaudeAccountUsageFormatting.remainingBarColor(0, dimmed: false), .red)
        XCTAssertEqual(ClaudeAccountUsageFormatting.remainingBarColor(20, dimmed: false), .red)
        XCTAssertEqual(ClaudeAccountUsageFormatting.remainingBarColor(21, dimmed: false), .green)
        XCTAssertEqual(ClaudeAccountUsageFormatting.remainingBarColor(100, dimmed: false), .green)
        XCTAssertEqual(ClaudeAccountUsageFormatting.remainingBarColor(10, dimmed: true), .secondary)
        XCTAssertEqual(ClaudeAccountUsageFormatting.remainingBarColor(90, dimmed: true), .secondary)
        for pct in [0, 19, 20, 21, 50, 100] {
            XCTAssertEqual(
                ClaudeAccountUsageFormatting.remainingBarColor(pct, dimmed: false),
                UsageRowView.color(pct),
                "剩餘 \(pct)% 警戒色應與 UsageRowView 一致"
            )
        }
    }

    func testUsedPercentRemainsUntouchedForFallbackLogic() throws {
        let now = ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z")!
        let parsed = try XCTUnwrap(ClaudeUsageWindow.parse("""
        Current session: 80% used · resets Jan 15 at 11:00am (UTC)
        Current week (all models): 30% remaining · resets Jan 18 at 8:00am (UTC)
        """, now: now))

        // 內部 usedPercent 不變（供排程／切帳邏輯使用）
        XCTAssertEqual(parsed.map(\.usedPercent), [80, 70])
        let snap = ClaudeUsageSnapshot(windows: parsed, readAt: now, error: nil, isLoading: false, isStale: false, isDataExpired: false)
        // 5 小時剩餘 20% < reserve 25% → 切帳邏輯照原規則阻擋
        XCTAssertEqual(snap.available(now, reserve: 25), "5 小時剩餘低於 25%")
        // 卡片顯示層換算成剩餘 20% / 30%
        XCTAssertEqual(parsed.map { ClaudeAccountUsageFormatting.remainingPercent(fromUsedPercent: $0.usedPercent) }, [20, 30])
    }
}
