import Foundation
import XCTest
@testable import Workbench

/// 過了重置點後的補查：每個重置點最多一次、不成迴圈。查詢用計數器代替，不連網。
@MainActor
final class UsageResetRequeryTests: XCTestCase {

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func bucket(_ reset: Date) -> UsageBucket {
        UsageBucket(label: "5 小時", used: 30, resets: "x", resetAt: reset)
    }

    /// 回傳這次檢查觸發了幾次（主要來源, 額外卡）。
    private func check(_ monitor: UsageMonitor, _ offset: TimeInterval) -> [Int] {
        var core = 0, extra = 0
        monitor.checkPassedResets(now: start.addingTimeInterval(offset),
                                  refreshCore: { core += 1 }, refreshExtra: { extra += 1 })
        return [core, extra]
    }

    func testEachResetPointRequeriesOnce() {
        let monitor = UsageMonitor.makeForUnitTest()
        monitor.codexBuckets = [bucket(start.addingTimeInterval(60))]
        monitor.lastCoreAttemptAt = start

        XCTAssertEqual(check(monitor, 30), [0, 0], "還沒到重置點")
        XCTAssertEqual(check(monitor, 90), [1, 0])
        XCTAssertEqual(check(monitor, 120), [0, 0])
        XCTAssertEqual(check(monitor, 3600), [0, 0], "來源仍回舊的重置時間也不再查")

        monitor.codexBuckets = [bucket(start.addingTimeInterval(7200))]
        XCTAssertEqual(check(monitor, 7201), [1, 0], "新的重置點再查一次")
        XCTAssertEqual(check(monitor, 7231), [0, 0])
    }

    func testRegularRefreshAfterResetConsumesThePoint() {
        let monitor = UsageMonitor.makeForUnitTest()
        monitor.buckets = [bucket(start.addingTimeInterval(60))]
        monitor.lastCoreAttemptAt = start.addingTimeInterval(61)

        XCTAssertEqual(check(monitor, 90), [0, 0])
    }

    func testSourceReturningImmediatelyExpiringResetsIsRateLimited() {
        let monitor = UsageMonitor.makeForUnitTest()
        monitor.lastCoreAttemptAt = start
        var count = 0
        // 每 30 秒檢查一次、每次回來的重置點都是 1 秒後：一小時最多 12 次
        for tick in 1...120 {
            let now = start.addingTimeInterval(Double(tick) * 30)
            monitor.checkPassedResets(now: now, refreshCore: { count += 1 }, refreshExtra: {})
            monitor.buckets = [bucket(now.addingTimeInterval(1))]
        }

        XCTAssertGreaterThan(count, 0)
        XCTAssertLessThanOrEqual(count, 12)
    }

    func testExtraPoolsRequeryExceptGroq() {
        let monitor = UsageMonitor.makeForUnitTest()
        let reset = start.addingTimeInterval(60)
        monitor.lastExtraAttemptAt = start
        monitor.setExtraPoolsForTest(remote: [ExtraKeyPool(name: "Groq", source: "x", buckets: [bucket(reset)])])
        XCTAssertEqual(check(monitor, 90), [0, 0], "Groq 探測吃額度，不因回補點補查")

        monitor.setExtraPoolsForTest(remote: [ExtraKeyPool(name: "OpenRouter", source: "x", buckets: [bucket(reset)])])
        XCTAssertEqual(check(monitor, 120), [0, 1])
        XCTAssertEqual(check(monitor, 150), [0, 0])
    }

    func testNothingIsRequeriedBeforeTheFirstQuery() {
        let monitor = UsageMonitor.makeForUnitTest()
        monitor.buckets = [bucket(start)]

        XCTAssertEqual(check(monitor, 90), [0, 0])
    }

    func testKaggleCacheRefetchesOncePerPassedRefresh() {
        let cache = KaggleQuotaCache(fileURL: nil)
        let iso = ISO8601DateFormatter().string(from: start.addingTimeInterval(60))
        let body = Data(#"[{"resource":"GPU","used":"1h","remaining":"2h","total":"3h","refreshAt":"\#(iso)"}]"#.utf8)
        var fetches = 0
        func get(_ offset: TimeInterval) {
            _ = cache.getOrFetch(now: start.addingTimeInterval(offset), fetch: { fetches += 1; return (body, nil) })
        }
        let parsed = ExtraKeyPools.parseKaggleQuota(body)
        XCTAssertEqual(parsed?.first?.refreshAt, start.addingTimeInterval(60), "假資料要解析得出重置時間")

        get(0); get(30)
        XCTAssertEqual(fetches, 1)
        get(90)
        XCTAssertEqual(fetches, 2, "30 分鐘快取內但跨過重置點")
        get(120); get(150)
        XCTAssertEqual(fetches, 2)
    }

    func testFirstCheckRedrawsRowsThatExpiredSinceLaunch() {
        let monitor = UsageMonitor.makeForUnitTest()
        monitor.setExtraPoolsForTest(remote: [ExtraKeyPool(name: "Groq", source: "x", buckets: [bucket(start)])])
        var redraws = 0
        let sink = monitor.objectWillChange.sink { redraws += 1 }
        defer { sink.cancel() }

        XCTAssertEqual(check(monitor, 30), [0, 0])
        XCTAssertEqual(redraws, 1)
        _ = check(monitor, 60)
        XCTAssertEqual(redraws, 1, "同一個重置點不重畫第二次")
    }

    func testNoRequeryWhileAgyIsLoading() {
        let monitor = UsageMonitor.makeForUnitTest()
        monitor.codexBuckets = [bucket(start.addingTimeInterval(10))]
        monitor.agyBuckets = [bucket(start.addingTimeInterval(15))]
        monitor.lastCoreAttemptAt = start
        monitor.agyLoading = true

        XCTAssertEqual(check(monitor, 30), [0, 0])
        XCTAssertEqual(monitor.lastCoreAttemptAt, start, "重置點不得被消耗")
        monitor.agyLoading = false
        XCTAssertEqual(check(monitor, 60), [1, 0])
    }

    func testMainRefreshThatSkippedAgyDoesNotConsumeAgyResetPoint() {
        let monitor = UsageMonitor.makeForUnitTest()
        monitor.agyBuckets = [bucket(start.addingTimeInterval(60))]
        monitor.lastAgyAttemptAt = start
        monitor.lastCoreAttemptAt = start.addingTimeInterval(100)   // 之後的定期刷新跳過了 agy

        XCTAssertEqual(check(monitor, 200), [1, 0])
        XCTAssertEqual(check(monitor, 600), [0, 0])
    }

    func testExpiryWithoutRequeryStillRewritesSnapshot() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codenv-reset-snapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "codenv-reset-snapshot-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let file = dir.appendingPathComponent("out/usage-snapshot.json")
        var now = start
        let monitor = UsageMonitor.makeForUnitTest()
        let writer = UsageSnapshotWriter(
            debounceInterval: 0, maxWaitInterval: 0,
            targetURLProvider: { file }, cacheStateDirProvider: { dir.appendingPathComponent("cache") },
            defaultsProvider: { defaults }, nowProvider: { now },
            observeAppTermination: false
        )
        monitor.setSnapshotWriterForTest(writer)
        monitor.setExtraPoolsForTest(remote: [ExtraKeyPool(name: "Groq", source: "x",
                                                           buckets: [bucket(start.addingTimeInterval(1))])])
        writer.noteMainCycleCompleted()
        writer.waitForPendingWritesForTest()
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("expired_reset"))

        now = start.addingTimeInterval(30)
        _ = check(monitor, 30)
        writer.waitForPendingWritesForTest()
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("expired_reset"))
    }
}
