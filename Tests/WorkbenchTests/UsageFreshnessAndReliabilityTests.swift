import Foundation
import XCTest
@testable import Workbench

@MainActor
final class UsageFreshnessAndReliabilityTests: XCTestCase {

    private var tempDirs: [URL] = []

    override func tearDown() {
        EventLog.testSink = nil
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ label: String = #function) throws -> URL {
        let sanitized = label.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("codenv-usage-rel-\(sanitized)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempDirs.append(url)
        return url
    }

    // MARK: - 7a. 過期與重置純函式、狀態列變灰、Syrtis expiredReset 排除合計

    func testUsageFreshnessEvaluateAndAgeLabel() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)

        // 週期 5 分鐘：10 分鐘以內皆為 fresh
        XCTAssertEqual(
            UsageFreshness.evaluate(lastUpdatedAt: base, now: base.addingTimeInterval(10 * 60), cycleMinutes: 5),
            .fresh
        )
        // 超過 2 個週期（11 分鐘）→ stale(11)
        XCTAssertEqual(
            UsageFreshness.evaluate(lastUpdatedAt: base, now: base.addingTimeInterval(11 * 60), cycleMinutes: 5),
            .stale(minutes: 11)
        )
        XCTAssertEqual(UsageFreshness.ageLabel(minutes: 11), "11 分鐘前")
        XCTAssertEqual(UsageFreshness.ageLabel(minutes: 59), "59 分鐘前")
        // ≥ 60 分鐘改顯示「N 小時前」
        XCTAssertEqual(UsageFreshness.ageLabel(minutes: 60), "1 小時前")
        XCTAssertEqual(UsageFreshness.ageLabel(minutes: 125), "2 小時前")

        // resetAt 已過（即使剛取樣）→ 優先判定 expiredReset
        let pastReset = base.addingTimeInterval(-30)
        XCTAssertEqual(
            UsageFreshness.evaluate(lastUpdatedAt: base, now: base, cycleMinutes: 5, resetAt: pastReset),
            .expiredReset
        )
        // resetAt == now 亦視為已過重置時間
        XCTAssertEqual(
            UsageFreshness.evaluate(lastUpdatedAt: base, now: base, cycleMinutes: 5, resetAt: base),
            .expiredReset
        )
        // resetAt 尚未到、取樣在 2 週期內 → fresh
        XCTAssertEqual(
            UsageFreshness.evaluate(lastUpdatedAt: base, now: base.addingTimeInterval(60), cycleMinutes: 5, resetAt: base.addingTimeInterval(3600)),
            .fresh
        )
    }

    func testClaudeStaleGlanceAndRecovery() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let monitor = UsageMonitor.makeForUnitTest()
        // 重置點放在本測試最晚的檢查時間（77 分鐘）之後：這裡只驗「資料變舊／恢復」，跨過重置點另有測試
        monitor.buckets = [
            UsageBucket(label: "5 小時", used: 20, resets: "今天 22:00", resetAt: base.addingTimeInterval(3 * 3600)),
            UsageBucket(label: "每週", used: 40, resets: "12/20 01:00", resetAt: base.addingTimeInterval(86400)),
        ]
        monitor.setReadMetadataForTest(claudeReadAt: base)

        // 剛更新（5 分鐘後，週期 5 分鐘）→ 正常不變灰
        let freshGroups = monitor.glanceGroups(now: base.addingTimeInterval(5 * 60), cycleMinutes: 5)
        let freshCC = try? XCTUnwrap(freshGroups.first(where: { $0.key == "cc" }))
        XCTAssertNil(freshCC?.staleText)

        // 超過 2 個週期（15 分鐘後）→ 資料仍帶「15 分鐘前」、額度列整組變灰但不渲染獨立更新時間欄，改於滑過提示保留
        let staleGroups = monitor.glanceGroups(now: base.addingTimeInterval(15 * 60), cycleMinutes: 5)
        let staleCC = staleGroups.first(where: { $0.key == "cc" })
        XCTAssertEqual(staleCC?.staleText, "15 分鐘前")
        XCTAssertTrue(staleCC?.tip.contains("資料已過期（15 分鐘前）") == true)
        XCTAssertEqual(
            staleCC?.tip.components(separatedBy: "資料已過期（15 分鐘前）").count,
            2,
            "滑過提示不應重複出現過期文案"
        )
        let probe = UsageGlanceStrip.probeLines(for: staleGroups, width: 480)
        XCTAssertFalse(probe.contains(where: { $0.contains("15 分鐘前") || $0.contains("分鐘前") || $0.contains("小時前") }))
        XCTAssertTrue(probe.contains("  col label=week value=60% level=stale"))
        XCTAssertTrue(probe.contains("  col label=5h value=80% level=stale"))

        // 超過 60 分鐘（75 分鐘後）→ staleText 改「1 小時前」，額度列同樣不顯示更新時間文字
        let hourStaleGroups = monitor.glanceGroups(now: base.addingTimeInterval(75 * 60), cycleMinutes: 5)
        let hourStaleCC = hourStaleGroups.first(where: { $0.key == "cc" })
        XCTAssertEqual(hourStaleCC?.staleText, "1 小時前")
        XCTAssertTrue(hourStaleCC?.tip.contains("資料已過期（1 小時前）") == true)
        let hourProbe = UsageGlanceStrip.probeLines(for: hourStaleGroups, width: 480)
        XCTAssertFalse(hourProbe.contains(where: { $0.contains("1 小時前") || $0.contains("小時前") }))
        XCTAssertTrue(hourProbe.contains("  col label=week value=60% level=stale"))
        XCTAssertTrue(hourProbe.contains("  col label=5h value=80% level=stale"))

        // 成功更新後恢復正常
        let refreshedAt = base.addingTimeInterval(76 * 60)
        monitor.setReadMetadataForTest(claudeReadAt: refreshedAt)
        let recoveredGroups = monitor.glanceGroups(now: refreshedAt.addingTimeInterval(60), cycleMinutes: 5)
        XCTAssertNil(recoveredGroups.first(where: { $0.key == "cc" })?.staleText)
        let recoveredProbe = UsageGlanceStrip.probeLines(for: recoveredGroups, width: 480)
        XCTAssertTrue(recoveredProbe.contains("  col label=week value=60% level=green"))
        XCTAssertTrue(recoveredProbe.contains("  col label=5h value=80% level=green"))
    }

    func testUsageGlanceStripHidesStaleAgeTextButPreservesDimmingAndTooltip() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let futureWeek = now.addingTimeInterval(3 * 86400)
        let futureFive = now.addingTimeInterval(3600)

        let staleClaude = UsageGlanceGroup(
            key: "cc",
            name: "Claude",
            symbol: "asterisk",
            items: UsageMonitor.standardGlanceItems(
                "Claude",
                buckets: [
                    UsageBucket(label: "每週", used: 35, resets: "12/20 01:00", resetAt: futureWeek),
                    UsageBucket(label: "5 小時", used: 85, resets: "今天 22:00", resetAt: futureFive),
                ],
                week: "每週",
                five: "5 小時"
            ),
            footer: "資料已過期（2 小時前）",
            staleText: "2 小時前"
        )
        let freshCodex = UsageGlanceGroup(
            key: "codex",
            name: "Codex",
            symbol: "hexagon",
            items: UsageMonitor.codexGlanceItems(
                accounts: [],
                fallback: [
                    UsageBucket(label: "每週", used: 45, resets: "12/20 01:00", resetAt: futureWeek),
                    UsageBucket(label: "5 小時", used: 70, resets: "今天 22:00", resetAt: futureFive),
                ]
            ),
            staleText: nil
        )
        let staleAgy = UsageGlanceGroup(
            key: "agy",
            name: "agy",
            symbol: "sparkle",
            items: UsageMonitor.agyGlanceItems(
                [
                    UsageBucket(label: "Gemini 每週", used: 20, resets: "12/20 01:00", resetAt: futureWeek),
                    UsageBucket(label: "Gemini 5 小時", used: 10, resets: "今天 22:00", resetAt: futureFive),
                ],
                tips: [:],
                week: "每週",
                five: "5 小時"
            ),
            footer: "使用中：alpha｜另有 1 個帳號（底列為 2 帳號合計）",
            staleText: "4 小時前"
        )

        let probe = UsageGlanceStrip.probeLines(for: [staleClaude, freshCodex, staleAgy], width: 480)
        // 不渲染任何「N 小時前」更新時間欄
        XCTAssertFalse(probe.contains(where: { $0.contains("2 小時前") || $0.contains("4 小時前") || $0.contains("小時前") }))
        // 保留 week / 5h 標籤與百分比；過期組維持 level=stale（整組變灰），未過期組維持正常顏色
        let colLines = probe.filter { $0.hasPrefix("  col ") }
        XCTAssertEqual(colLines, [
            "  col label=week value=65% level=stale",
            "  col label=5h value=15% level=stale",
            "  col label=week value=55% level=green",
            "  col label=5h value=30% level=yellow",
            "  col label=week value=80% level=stale",
            "  col label=5h value=90% level=stale",
        ])
        // 過期資料的低額度警示在 parts() 中仍維持抑制（不紅字）
        XCTAssertTrue(staleClaude.parts().allSatisfy { !$0.low })
        // 滑過提示仍保留過期時間（Claude 不重複、agy 在原有 footer 後補上過期提示、Codex 無過期提示）
        XCTAssertTrue(staleClaude.tip.contains("資料已過期（2 小時前）"))
        XCTAssertEqual(staleClaude.tip.components(separatedBy: "資料已過期（2 小時前）").count, 2)
        XCTAssertTrue(staleAgy.tip.contains("使用中：alpha｜另有 1 個帳號（底列為 2 帳號合計）"))
        XCTAssertTrue(staleAgy.tip.contains("資料已過期（4 小時前）"))
        XCTAssertFalse(freshCodex.tip.contains("資料已過期"))
    }

    func testSyrtisExpiredResetExcludedFromTotalAndCollapsedSummary() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let past5h = now.addingTimeInterval(-120)
        let futureWeek = now.addingTimeInterval(3 * 86400)
        let twoHoursAgo = now.addingTimeInterval(-2 * 3600)

        let snapA = SyrtisScopeSnapshot(
            accountScope: "scope-a",
            windows: [
                SyrtisQuotaReader.gemini5hKey: SyrtisWindowSample(windowKey: SyrtisQuotaReader.gemini5hKey, usedPercent: 80, resetAt: past5h, sampledAt: twoHoursAgo),
                SyrtisQuotaReader.geminiWeeklyKey: SyrtisWindowSample(windowKey: SyrtisQuotaReader.geminiWeeklyKey, usedPercent: 30, resetAt: futureWeek, sampledAt: twoHoursAgo),
            ],
            latestSampledAt: twoHoursAgo
        )
        let bucketsA = SyrtisQuotaReader.buildBuckets(from: snapA, now: now)
        let b5h = bucketsA.first(where: { $0.label == "Gemini 5 小時" })
        let bWeek = bucketsA.first(where: { $0.label == "Gemini 每週" })
        XCTAssertEqual(b5h?.isExpiredReset, true)
        XCTAssertEqual(b5h?.sampledAt, twoHoursAgo)
        XCTAssertEqual(bWeek?.isExpiredReset, false)

        let acctA = AgySwapAccountDisplay(
            name: "acct-a",
            isActive: false,
            state: .live,
            readAt: twoHoursAgo,
            ageText: "2 小時前",
            buckets: bucketsA,
            source: "syrtis"
        )
        let acctB = AgySwapAccountDisplay(
            name: "acct-b",
            isActive: true,
            state: .live,
            readAt: now,
            ageText: "剛剛",
            buckets: [
                UsageBucket(label: "Gemini 5 小時", used: 60, resets: "今天 20:00", resetAt: now.addingTimeInterval(3600), sampledAt: now),
                UsageBucket(label: "Gemini 每週", used: 50, resets: "12/15 00:00", resetAt: futureWeek, sampledAt: now),
            ],
            source: "mac"
        )

        // 收合摘要：acct-a 的 5h 已過重置時間不顯示百分比，每週仍顯示 70%
        let summaryA = AgyAccountSectionPresentation.collapsedSummaryPercents(for: acctA, now: now)
        XCTAssertNil(summaryA.fiveHour)
        XCTAssertEqual(summaryA.weekly, 70)
    }

    // MARK: - 7b. 失敗紀錄清洗、截斷、10 分鐘節流與成功後重記、stderr 2 KB 不卡管線

    func testFailureLoggerFormatSanitizationAndThrottling() {
        let home = "/Users/exampleuser"
        let longOut = "\(home)/secret-proj " + String(repeating: "A", count: 260)
        let longErr = "Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig sk-testsecret1234567890 token=abc123456 \(home)/.config " + String(repeating: "E", count: 350)
        let result = UsageCommandResult(
            command: "claude -p /usage --no-session-persistence",
            stdout: longOut,
            stderr: longErr,
            exitCode: 1,
            timedOut: false,
            launched: true
        )

        let msg = UsageFailureLogger.formatFailureMessage(result: result, reason: "解析失敗", homePath: home)
        XCTAssertTrue(msg.contains("結束碼=1"))
        XCTAssertTrue(msg.contains("逾時=否"))
        XCTAssertFalse(msg.contains(home), "家目錄路徑必須換成 ~")
        XCTAssertFalse(msg.contains("sk-testsecret1234567890"), "金鑰必須遮蔽")
        XCTAssertFalse(msg.contains("abc123456"), "token 值必須遮蔽")

        let logger = UsageFailureLogger()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var logged: [(String, String)] = []
        let sink: (String, String) -> Void = { logged.append(($0, $1)) }

        // 第 1 次失敗：寫入
        XCTAssertTrue(logger.logFailureIfNeeded(sourcePrefix: "claude", failureKind: "解析失敗", result: result, now: t0, homePath: home, sink: sink))
        XCTAssertEqual(logged.count, 1)
        XCTAssertEqual(logged[0].0, "用量")

        // 5 分鐘後同種失敗：被節流不寫
        XCTAssertFalse(logger.logFailureIfNeeded(sourcePrefix: "claude", failureKind: "解析失敗", result: result, now: t0.addingTimeInterval(5 * 60), homePath: home, sink: sink))
        XCTAssertEqual(logged.count, 1)

        // 10 分鐘後同種失敗：重新寫入
        XCTAssertTrue(logger.logFailureIfNeeded(sourcePrefix: "claude", failureKind: "解析失敗", result: result, now: t0.addingTimeInterval(10 * 60), homePath: home, sink: sink))
        XCTAssertEqual(logged.count, 2)

        // 成功後即使 1 分鐘內再失敗也要重新寫入
        logger.recordSuccess(sourcePrefix: "claude")
        XCTAssertTrue(logger.logFailureIfNeeded(sourcePrefix: "claude", failureKind: "解析失敗", result: result, now: t0.addingTimeInterval(11 * 60), homePath: home, sink: sink))
        XCTAssertEqual(logged.count, 3)
    }

    func testRunProcessDetailedCapturesBoundedStderrExitCodeAndTimeout() {
        // 產生 8 KB stderr，驗證管線不卡死且保留上限 2 KB，同時正確回報結束碼 7
        let res = UsageMonitor.runProcessDetailed(
            "/bin/sh",
            ["-c", "printf 'hello-out'; head -c 8192 /dev/zero | tr '\\0' 'x' >&2; exit 7"],
            timeout: 5,
            stderrByteLimit: 2048
        )
        XCTAssertTrue(res.launched)
        XCTAssertFalse(res.timedOut)
        XCTAssertEqual(res.exitCode, 7)
        XCTAssertEqual(res.stdout, "hello-out")
        XCTAssertEqual(res.stderr.utf8.count, 2048)

        // 逾時測試：0.3 秒殺掉 sleep 5
        let timedOutRes = UsageMonitor.runProcessDetailed(
            "/bin/sleep",
            ["5"],
            timeout: 0.3,
            stderrByteLimit: 2048
        )
        XCTAssertTrue(timedOutRes.launched)
        XCTAssertTrue(timedOutRes.timedOut)
        XCTAssertEqual(timedOutRes.exitCode, -1)
    }

    // MARK: - 9. Claude Code 缺 5 小時補條（卡片、狀態列、usage-snapshot.json 與 Fable 隱藏）

    func testClaudeParseSynthesizesFiveHourBucketWhenMissingAndPreservesFableHidden() {
        // 只有每週、沒有 Current session → 自動補一條 5 小時（used=0, resets="尚未開始", isNotStarted=true）
        let onlyWeekly = """
        Current week (all models): 42% used · day 3 of 7 · resets Oct 24 at 1am (Asia/Taipei)
        Current week (Fable): 15% used · resets Oct 24 at 1am (Asia/Taipei)
        """
        let parsed = UsageMonitor.parse(onlyWeekly)
        XCTAssertEqual(parsed.map(\.label), ["5 小時", "每週"])
        XCTAssertEqual(parsed[0].used, 0)
        XCTAssertEqual(parsed[0].remaining, 100)
        XCTAssertEqual(parsed[0].resets, "尚未開始")
        XCTAssertNil(parsed[0].resetAt)
        XCTAssertTrue(parsed[0].isNotStarted)
        XCTAssertEqual(parsed[1].used, 42)
        XCTAssertFalse(parsed[1].isNotStarted)

        // 只有被隱藏的 Fable → 不可誤補 5 小時
        let onlyFable = "Current week (Fable): 15% used · resets Oct 24 at 1am (Asia/Taipei)"
        XCTAssertTrue(UsageMonitor.parse(onlyFable).isEmpty)

        // 原本就有 Current session → 不重複補，isNotStarted=false
        let fullOutput = """
        Current session: 25% used · 1h 10m of 5h · resets Oct 22 at 10pm (Asia/Taipei)
        Current week (all models): 42% used · resets Oct 24 at 1am (Asia/Taipei)
        """
        let fullParsed = UsageMonitor.parse(fullOutput)
        XCTAssertEqual(fullParsed.map(\.label), ["5 小時", "每週"])
        XCTAssertEqual(fullParsed[0].used, 25)
        XCTAssertFalse(fullParsed[0].isNotStarted)
    }

    func testClaudeMissingFiveHourHandledInGlanceRowsAndSnapshot() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let monitor = UsageMonitor.makeForUnitTest()
        // 刻意只給「每週」不給「5 小時」，驗證 rows、glance、snapshot 三處都不漏
        monitor.buckets = [
            UsageBucket(label: "每週", used: 35, resets: "12/20 01:00", resetAt: now.addingTimeInterval(86400)),
        ]
        monitor.setReadMetadataForTest(claudeReadAt: now)

        // 卡片 rows
        let ccRows = monitor.rows(.cc)
        XCTAssertEqual(ccRows.map(\.label), ["5 小時", "每週"])
        XCTAssertTrue(ccRows[0].bucket.isNotStarted)

        // 狀態列 glance
        let groups = monitor.glanceGroups(now: now, cycleMinutes: 5)
        let ccGroup = try XCTUnwrap(groups.first(where: { $0.key == "cc" }))
        XCTAssertEqual(ccGroup.items.count, 2)
        XCTAssertEqual(ccGroup.items[1].short, "5h")
        XCTAssertEqual(ccGroup.items[1].bucket?.isNotStarted, true)
        XCTAssertTrue(ccGroup.tip.contains("尚未開始"))

        // usage-snapshot.json
        let payload = UsageSnapshotWriter.buildPayload(monitor: monitor, now: now)
        let pools = try XCTUnwrap(payload["pools"] as? [[String: Any]])
        let claudePool = try XCTUnwrap(pools.first(where: { ($0["id"] as? String) == "claude" }))
        let snapBuckets = try XCTUnwrap(claudePool["buckets"] as? [[String: Any]])
        XCTAssertEqual(snapBuckets.count, 2)
        XCTAssertEqual(snapBuckets[0]["label"] as? String, "5 小時")
        XCTAssertEqual(snapBuckets[0]["used_pct"] as? Int, 0)
        XCTAssertEqual(snapBuckets[0]["status"] as? String, "not_started")
        XCTAssertTrue(snapBuckets[0]["reset_at"] is NSNull)
        XCTAssertEqual(snapBuckets[1]["label"] as? String, "每週")
        XCTAssertNil(snapBuckets[1]["status"])
    }

    // MARK: - 測試掛鉤隔離驗證（只在帶 --state-dir 時生效）

    func testTestHooksOnlyActiveWithStateDirFlag() throws {
        let dir = try makeTempDir()
        let fakeUsageFile = dir.appendingPathComponent("claude-usage.txt")
        let fakeSyrtisFile = dir.appendingPathComponent("fake-syrtis.json")
        try "Current week (all models): 18% used · resets Oct 24 at 1am (Asia/Taipei)\n".write(to: fakeUsageFile, atomically: true, encoding: .utf8)
        try Data("{\"series\":[]}".utf8).write(to: fakeSyrtisFile)

        let env: [String: String] = [
            "CODENV_TEST_CLAUDE_USAGE_FILE": fakeUsageFile.path,
            "CODENV_TEST_USAGE_NOW_OFFSET_MIN": "45",
            "CODENV_TEST_SYRTIS_HISTORY": fakeSyrtisFile.path,
        ]
        let baseNow = Date(timeIntervalSince1970: 1_800_000_000)
        let formalArgs = ["Workbench"]
        let testArgs = ["Workbench", "--state-dir", dir.path]

        // 正式實例（無 --state-dir）：完全不讀測試掛鉤
        XCTAssertNil(UsageMonitor.testClaudeUsageFilePath(arguments: formalArgs, environment: env))
        XCTAssertEqual(UsageMonitor.effectiveNow(base: baseNow, arguments: formalArgs, environment: env), baseNow)
        let formalSwapConfig = AgySwapConfig.from(arguments: formalArgs)
        let formalSyrtis = SyrtisQuotaConfig.current(
            swapConfig: formalSwapConfig,
            environment: env,
            homeDir: dir,
            formalSupportDir: dir
        )
        XCTAssertNotEqual(formalSyrtis.historyFileURL, fakeSyrtisFile.standardizedFileURL)

        // 測試實例（有 --state-dir）：三個測試掛鉤皆生效
        XCTAssertEqual(UsageMonitor.testClaudeUsageFilePath(arguments: testArgs, environment: env), fakeUsageFile.path)
        XCTAssertEqual(
            UsageMonitor.effectiveNow(base: baseNow, arguments: testArgs, environment: env),
            baseNow.addingTimeInterval(45 * 60)
        )
        let testSwapConfig = AgySwapConfig.from(arguments: testArgs)
        let testSyrtis = SyrtisQuotaConfig.current(
            swapConfig: testSwapConfig,
            environment: env,
            homeDir: dir,
            formalSupportDir: dir
        )
        XCTAssertTrue(testSyrtis.enabled)
        XCTAssertEqual(testSyrtis.historyFileURL, fakeSyrtisFile.standardizedFileURL)

        // readTestClaudeUsageFile：有檔成功、空檔與缺檔模擬失敗
        let okRes = UsageMonitor.readTestClaudeUsageFile(path: fakeUsageFile.path)
        XCTAssertEqual(okRes.exitCode, 0)
        XCTAssertEqual(UsageMonitor.parse(okRes.stdout).map(\.label), ["5 小時", "每週"])

        let emptyFile = dir.appendingPathComponent("empty.txt")
        try "".write(to: emptyFile, atomically: true, encoding: .utf8)
        let emptyRes = UsageMonitor.readTestClaudeUsageFile(path: emptyFile.path)
        XCTAssertTrue(UsageMonitor.parse(emptyRes.stdout).isEmpty)

        let missingRes = UsageMonitor.readTestClaudeUsageFile(path: dir.appendingPathComponent("no-such-file.txt").path)
        XCTAssertEqual(missingRes.exitCode, 1)
        XCTAssertFalse(missingRes.stderr.isEmpty)
        XCTAssertTrue(UsageMonitor.parse(missingRes.stdout).isEmpty)
    }

    func testNonClaudeFailureLogOmitsStdout() {
        let r = UsageCommandResult(command: "gh api copilot", stdout: "login: someone-private", stderr: "boom", exitCode: 1, timedOut: false, launched: true)
        var lines: [String] = []
        let logger = UsageFailureLogger()
        logger.logFailureIfNeeded(sourcePrefix: "copilot", failureKind: "k", result: r, sink: { lines.append($1) })
        logger.logFailureIfNeeded(sourcePrefix: "claude", failureKind: "k", result: UsageCommandResult(command: "claude", stdout: "visible-claude-out", stderr: "", exitCode: 1, timedOut: false, launched: true), sink: { lines.append($1) })
        XCTAssertEqual(lines.count, 2)
        XCTAssertFalse(lines[0].contains("someone-private"), lines[0])
        XCTAssertTrue(lines[0].contains("stderr=boom"))
        XCTAssertTrue(lines[1].contains("visible-claude-out"))
    }
}
