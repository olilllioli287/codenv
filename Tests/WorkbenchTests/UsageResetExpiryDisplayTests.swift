import Foundation
import XCTest
@testable import Workbench

/// 重置時刻早於「現在」時，用量卡與用量摘要不得再把它當未來時間顯示。
/// 全部用注入的現在時間；只用記憶體資料，不讀寫任何真實紀錄、不連網。
@MainActor
final class UsageResetExpiryDisplayTests: XCTestCase {

    private let probedAt = Date(timeIntervalSince1970: 1_800_000_000)
    private var expiredText: String { L("已重置，待更新") }

    private func groqPool() throws -> ExtraKeyPool {
        // 每日請求 14 分鐘後回補、每分鐘 token 0.2 秒後重置（使用者回報的那張卡）
        let rows = try XCTUnwrap(ExtraKeyPools.parseGroq([
            "x-ratelimit-remaining-requests": "990", "x-ratelimit-limit-requests": "1000",
            "x-ratelimit-reset-requests": "14m",
            "x-ratelimit-remaining-tokens": "7990", "x-ratelimit-limit-tokens": "8000",
            "x-ratelimit-reset-tokens": "200ms",
        ], now: probedAt))
        return ExtraKeyPool(name: "Groq", source: "官方數字", buckets: rows, readAt: probedAt)
    }

    func testExtraCardMarksPassedResetsExpired() throws {
        let pool = try groqPool()
        let lines = ExtraKeyPoolCard.displayLines(for: pool, now: probedAt.addingTimeInterval(27 * 60))

        XCTAssertFalse(lines.contains { $0.contains("下一次回補") }, "\(lines)")
        XCTAssertFalse(lines.contains(L("\(pool.buckets[1].resets) 重置")), "\(lines)")
        XCTAssertEqual(lines.filter { $0 == expiredText }.count, 2, "\(lines)")
        XCTAssertFalse(lines.contains { $0.hasSuffix("%") }, "過期列不顯示舊百分比：\(lines)")
    }

    func testExtraCardKeepsFutureResetsUnchanged() throws {
        let pool = try groqPool()
        let lines = ExtraKeyPoolCard.displayLines(for: pool, now: probedAt)

        XCTAssertTrue(lines.contains(L("\(pool.buckets[0].resets) 重置")), "\(lines)")
        XCTAssertTrue(lines.contains(L("\(pool.buckets[1].resets) 重置")), "\(lines)")
        XCTAssertFalse(lines.contains(expiredText), "\(lines)")
    }

    func testKaggleNoteMarksPassedRefreshExpired() {
        let refresh = probedAt.addingTimeInterval(3600)
        let stamp = PoolUsageSnapshot.shortDateTime(refresh)
        let pool = ExtraKeyPool(name: "Kaggle", source: "官方數字", buckets: [],
                                notes: ["每週 GPU 剩 12.00／30.00 小時，下次重置 \(stamp)"],
                                kaggleQuotas: [KaggleQuotaLine(resource: "GPU", remaining: 12, total: 30, refreshAt: refresh)])

        let before = ExtraKeyPoolCard.displayLines(for: pool, now: probedAt)
        XCTAssertTrue(before.contains { $0.contains("下次重置 \(stamp)") }, "\(before)")

        let after = ExtraKeyPoolCard.displayLines(for: pool, now: refresh.addingTimeInterval(1))
        XCTAssertFalse(after.contains { $0.contains(stamp) }, "\(after)")
        XCTAssertTrue(after.contains { $0.contains(expiredText) }, "\(after)")
    }

    func testGlanceSummaryMarksPassedResetExpired() throws {
        let monitor = UsageMonitor.makeForUnitTest()
        let reset = probedAt.addingTimeInterval(600)
        let resets = UsageMonitor.when(reset)
        monitor.buckets = [
            UsageBucket(label: L("每週"), used: 40, resets: resets, resetAt: reset),
            UsageBucket(label: L("5 小時"), used: 20, resets: resets, resetAt: reset),
        ]

        let future = try XCTUnwrap(monitor.glanceGroups(now: probedAt, cycleMinutes: 5).first)
        XCTAssertTrue(future.tip.contains(resets), future.tip)
        XCTAssertFalse(future.tip.contains(expiredText), future.tip)

        let past = try XCTUnwrap(monitor.glanceGroups(now: reset.addingTimeInterval(60), cycleMinutes: 5).first)
        XCTAssertFalse(past.tip.contains(resets), past.tip)
        XCTAssertTrue(past.tip.contains(expiredText), past.tip)
        XCTAssertEqual(past.plain, "— · —")
    }

    func testSnapshotMarksPassedResetExpired() throws {
        let monitor = UsageMonitor.makeForUnitTest()
        monitor.setExtraPoolsForTest(remote: [try groqPool()])
        let payload = UsageSnapshotWriter.buildPayload(monitor: monitor, now: probedAt.addingTimeInterval(27 * 60))
        let pools = try XCTUnwrap(payload["pools"] as? [[String: Any]])
        let groq = try XCTUnwrap(pools.first { $0["id"] as? String == "groq" })
        let buckets = try XCTUnwrap(groq["buckets"] as? [[String: Any]])

        XCTAssertEqual(buckets.compactMap { $0["status"] as? String }, ["expired_reset", "expired_reset"])
    }

    func testPoolCardTextMarksPassedResetExpired() throws {
        let past = probedAt.addingTimeInterval(-600), future = probedAt.addingTimeInterval(3 * 3600)
        let monitor = UsageMonitor.makeForUnitTest()
        monitor.buckets = [
            UsageBucket(label: L("5 小時"), used: 20, resets: "PAST-RESET", resetAt: past),
            UsageBucket(label: L("每週"), used: 40, resets: "FUTURE-RESET", resetAt: future),
        ]
        let cards = monitor.buildUsagePanelCards(onlyPool: .cc, now: probedAt, savedOrder: [])
        let lines = try XCTUnwrap(cards.first { $0.key == UsageCardOrder.poolKey(.cc) }).lines

        XCTAssertFalse(lines.contains { $0.contains("PAST-RESET") }, "\(lines)")
        XCTAssertTrue(lines.contains(expiredText), "\(lines)")
        XCTAssertTrue(lines.contains(L("\("FUTURE-RESET") 重置")), "\(lines)")
    }
}
