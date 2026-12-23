import SwiftUI
import XCTest
@testable import Workbench

/// 12/22 用量與額度審查：額外重置、5 小時窗不存在、衝刺檢查失敗上限等。時間一律用固定時鐘與台北時區。
final class UsageAuditTests: XCTestCase {
    private var originalZone: TimeZone!

    override func setUp() {
        super.setUp()
        originalZone = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "Asia/Taipei")!
    }

    override func tearDown() {
        NSTimeZone.default = originalZone
        super.tearDown()
    }

    private func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    private func snapshot(five: Int?, week: Int?, readAt: Date, fiveReset: Date? = nil, weekReset: Date? = nil,
                          error: String? = nil, stale: Bool = false) -> ClaudeUsageSnapshot {
        var windows: [ClaudeUsageWindow] = []
        if let five { windows.append(ClaudeUsageWindow(name: "session", usedPercent: five, resetAt: fiveReset, sourceTimeZone: nil)) }
        if let week { windows.append(ClaudeUsageWindow(name: "week (all models)", usedPercent: week, resetAt: weekReset, sourceTimeZone: nil)) }
        return ClaudeUsageSnapshot(windows: windows, readAt: readAt, error: error, isLoading: false, isStale: stale)
    }

    private func tripped(_ window: MaxWindow, left: Date, reset: Date?) -> Conversation {
        var c = Conversation(projectID: UUID(), title: "fixture")
        let id = UUID()
        c.claudeAccountID = id
        c.maxTrip = MaxTrip(target: id, session: c.claudeSession, window: window, left: left, reset: reset)
        return c
    }

    // MARK: 第 8 條：額外重置後提早切回

    func testExtraResetReturnsBeforeOriginalResetDate() {
        let left = at("2026-12-30T02:00:00Z"), reset = at("2027-01-03T02:00:00Z")
        var c = tripped(.weekly, left: left, reset: reset)
        let now = left.addingTimeInterval(3600)
        XCTAssertTrue(c.canReturn(now, usage: snapshot(five: 0, week: 0, readAt: now, weekReset: reset), overBudget: false),
                      "用量歸零、原重置日期不變時不必等四天")
        XCTAssertFalse(c.canReturn(now, usage: snapshot(five: 0, week: 25, readAt: now, weekReset: reset), overBudget: false),
                       "舊紀錄沒存切出時的用量，讀數要接近 0 才算歸零")
        c.maxTrip?.used = 100
        XCTAssertTrue(c.canReturn(now, usage: snapshot(five: nil, week: 25, readAt: now, weekReset: reset), overBudget: false),
                      "Ultra 沒有 5 小時窗也能切回")
        XCTAssertFalse(c.canReturn(now, usage: snapshot(five: 0, week: 76, readAt: now, weekReset: reset), overBudget: false),
                       "提早切回要兩窗都剩 25% 以上")
        XCTAssertFalse(c.canReturn(now, usage: snapshot(five: 0, week: 0, readAt: left.addingTimeInterval(1700), weekReset: reset), overBudget: false),
                       "冷卻時間內的讀數不算")
        XCTAssertFalse(c.canReturn(left.addingTimeInterval(1700), usage: snapshot(five: 0, week: 0, readAt: left.addingTimeInterval(1700), weekReset: reset), overBudget: false),
                       "切出未滿半小時不切回")
        XCTAssertFalse(c.canReturn(now, usage: snapshot(five: 0, week: 0, readAt: now.addingTimeInterval(-301), weekReset: reset), overBudget: false),
                       "讀數超過 5 分鐘不算新")
        XCTAssertFalse(c.canReturn(now, usage: snapshot(five: 0, week: 0, readAt: now, weekReset: reset, error: "無法取得", stale: true), overBudget: false),
                       "讀取失敗仍是未知")
        // 跨年前後：原訂重置到了照舊只看剩餘 1%。
        let after = reset.addingTimeInterval(60)
        XCTAssertTrue(c.canReturn(after, usage: snapshot(five: 0, week: 99, readAt: after, weekReset: reset.addingTimeInterval(7 * 86400)), overBudget: false))
    }

    func testMissingFiveHourWindowIsNotEvidenceOfReset() {
        let left = at("2026-12-31T14:00:00Z"), reset = at("2026-12-31T18:00:00Z"), week = at("2027-01-03T02:00:00Z")
        let now = left.addingTimeInterval(3600)
        var c = tripped(.five, left: left, reset: reset)
        for used in [100, nil] {
            c.maxTrip?.used = used
            XCTAssertFalse(c.canReturn(now, usage: snapshot(five: nil, week: 10, readAt: now, weekReset: week), overBudget: false),
                           "因 5 小時窗切出，讀數漏了這一行不能當成 0%")
            XCTAssertTrue(c.canReturn(now, usage: snapshot(five: 0, week: 10, readAt: now, weekReset: week), overBudget: false))
        }
        let after = reset.addingTimeInterval(60)
        XCTAssertTrue(c.canReturn(after, usage: snapshot(five: nil, week: 10, readAt: after, weekReset: week), overBudget: false), "原訂重置到了，沒有這個窗也能切回")
    }

    func testOnlyTrustworthyReadingIsRecordedWhenSwitching() {
        let now = at("2026-12-31T14:00:00Z"), later = now.addingTimeInterval(3600), week = at("2027-01-03T02:00:00Z")
        XCTAssertEqual(snapshot(five: 100, week: 40, readAt: now, fiveReset: later, weekReset: week).freshUsed(.five, now: now), 100)
        XCTAssertEqual(snapshot(five: 100, week: 40, readAt: now, fiveReset: later, weekReset: week).freshUsed(.daily, now: now), 40, "每日上限看每週窗")
        XCTAssertNil(snapshot(five: 100, week: 40, readAt: now, fiveReset: now.addingTimeInterval(-60), weekReset: week).freshUsed(.five, now: now), "上一期的窗")
        XCTAssertNil(snapshot(five: 100, week: 40, readAt: now.addingTimeInterval(-301), fiveReset: later, weekReset: week).freshUsed(.five, now: now), "讀數太舊")
        XCTAssertNil(snapshot(five: 100, week: 40, readAt: now, fiveReset: later, weekReset: week, error: "無法取得", stale: true).freshUsed(.five, now: now))
        XCTAssertNil(snapshot(five: nil, week: 40, readAt: now, weekReset: week).freshUsed(.five, now: now))
    }

    // MARK: 額度喚醒：額外重置後提早接續

    func testQuotaWakeFiresEarlyOnceAfterExtraReset() throws {
        let hit = at("2026-12-31T14:00:00Z"), week = at("2027-01-03T02:00:00Z")   // 台北 22:00；原訂 1/1 02:00 重置
        let file = ClaudeTestRoots.unitRoot!.appendingPathComponent("wakes-\(UUID().uuidString).json")
        let id = UUID()
        var usage = snapshot(five: 100, week: 40, readAt: hit, fiveReset: at("2026-12-31T18:00:00Z"), weekReset: week)
        var sent = 0
        func make() -> QuotaWakeStore {
            let s = QuotaWakeStore(fileURL: file, nowProvider: { hit }, defaultTimeZoneProvider: { TimeZone(identifier: "Asia/Taipei")! })
            s.roleOf = { _ in .commander }
            s.preflight = { _ in .ready }
            s.deliver = { _, _ in sent += 1; return true }
            s.fiveHourUsed = { usage.freshUsed(.five, now: $0) }
            s.wasZeroed = { usage.confirmsEarlyReset(of: $0, now: $1) }
            return s
        }
        func event() -> [String: Any] {
            ["type": "assistant", "isApiErrorMessage": true, "error": "rate_limit", "apiErrorStatus": 429,
             "message": ["model": "<synthetic>", "role": "assistant", "content": [["type": "text", "text": "You've hit your 5-hour limit · resets 2am (Asia/Taipei)"]]]]
        }
        var store = make()
        guard case .scheduled = store.handleRateLimitEvent(event(), for: id, now: hit) else { return XCTFail("應排程") }
        XCTAssertEqual(store.record(for: id)?.used, 100)
        var now = hit.addingTimeInterval(600)
        XCTAssertEqual(store.tick(now: now), [], "撞限前的讀數不算")
        usage = snapshot(five: 100, week: 40, readAt: now, fiveReset: at("2026-12-31T18:00:00Z"), weekReset: week)
        XCTAssertEqual(store.tick(now: now), [], "還是 100%")
        usage = snapshot(five: nil, week: 0, readAt: now, weekReset: week)
        XCTAssertEqual(store.tick(now: now), [], "漏了 5 小時那行不是證據")
        usage = snapshot(five: 0, week: 0, readAt: now, weekReset: week, error: "無法取得", stale: true)
        XCTAssertEqual(store.tick(now: now), [], "讀取失敗不是證據")
        usage = snapshot(five: 0, week: 0, readAt: now, weekReset: week)
        store = make()      // 重開 App 後仍記得撞限時的用量
        XCTAssertEqual(store.tick(now: now), [id])
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(store.record(for: id)?.attempts, 1, "提早接續照樣計入 2 次上限")
        // 又撞限：同一筆不能再提早，照原訂時間等
        now = now.addingTimeInterval(900)
        usage = snapshot(five: 100, week: 5, readAt: now, fiveReset: at("2026-12-31T18:00:00Z"), weekReset: week)
        guard case .scheduled = store.handleRateLimitEvent(event(), for: id, now: now) else { return XCTFail("第二次仍可排程") }
        now = now.addingTimeInterval(600)
        usage = snapshot(five: 0, week: 5, readAt: now, weekReset: week)
        store = make()
        XCTAssertEqual(store.tick(now: now), [], "每個聊天室只提早一次，重開也一樣")
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(store.tick(now: at("2026-12-31T18:02:00Z")), [id], "原訂時間到了照常接續")
        XCTAssertEqual(store.record(for: id)?.attempts, 2)
        store.cancelAndReset(for: id, reason: "使用者送出訊息")
        XCTAssertNil(store.record(for: id))
    }

    func testExtraResetRespectsDailySwitchLimitAndDailyBudget() {
        let left = at("2026-12-31T04:00:00Z"), reset = at("2027-01-03T02:00:00Z")
        var c = tripped(.weekly, left: left, reset: reset)
        let now = left.addingTimeInterval(3600)
        let zero = snapshot(five: 0, week: 0, readAt: now, weekReset: reset)
        for _ in 0..<4 { c.noteMove(now) }
        XCTAssertFalse(c.canReturn(now, usage: zero, overBudget: false), "一天 4 次的切換上限仍有效")
        let nextYear = at("2026-12-31T16:05:00Z")   // 台北 2027-01-01 00:05
        XCTAssertTrue(c.canReturn(nextYear, usage: snapshot(five: 0, week: 0, readAt: nextYear, weekReset: reset), overBudget: false), "跨年換日後上限重新算")
        var daily = tripped(.daily, left: left, reset: at("2026-12-31T16:00:00Z"))
        daily.fallbackDaily = true
        XCTAssertFalse(daily.canReturn(now, usage: snapshot(five: 0, week: 20, readAt: now, weekReset: reset), overBudget: true), "今日上限還沒解除就不切回")
        XCTAssertTrue(daily.canReturn(now, usage: zero, overBudget: false), "歸零後今日增加重新算，可以切回")
    }

    // MARK: 第 9 條：今日增加從歸零後重新算

    private func week(_ used: Int, _ reset: Date) -> ClaudeUsageWindow {
        ClaudeUsageWindow(name: "week (all models)", usedPercent: used, resetAt: reset, sourceTimeZone: nil)
    }
    private func record(_ used: Int, reset: Date?, at date: Date) {
        UsageLog.record([UsageLog.Observation(pool: "Claude Code · 每週", kind: "percent", remaining: 100 - used, total: 100, resetAt: reset)], at: date)
        UsageLog.flushForTesting()
    }
    /// 換一個重置日期查一次，讓下一次查詢像重開 App 那樣從紀錄檔重建基準。
    private func forgetBase(_ now: Date) { _ = UsageLog.weeklyIncrease(week(0, at("2030-01-01T00:00:00Z")), now: now) }

    func testDailyIncreaseRestartsAfterExtraResetAcrossNewYear() {
        let reset = at("2027-01-03T02:00:00Z")
        record(50, reset: reset, at: at("2026-12-31T15:50:00Z"))      // 台北 12/31 23:50
        let morning = at("2026-12-31T16:10:00Z")                      // 台北 1/1 00:10
        forgetBase(morning)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(51, reset), now: morning), 1)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(60, reset), now: at("2027-01-01T03:00:00Z")), 10)
        let afternoon = at("2027-01-01T06:00:00Z")
        XCTAssertEqual(UsageLog.weeklyIncrease(week(0, reset), now: afternoon), 0, "歸零當下從 0 起算")
        XCTAssertEqual(UsageLog.weeklyIncrease(week(11, reset), now: afternoon.addingTimeInterval(3600)), 11)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(12, reset), now: afternoon.addingTimeInterval(7200)), 12, "每日 12 點上限要重新生效")
        XCTAssertEqual(UsageLog.weeklyIncrease(week(11, reset), now: afternoon.addingTimeInterval(7300)), 11, "差 1 點的抖動不算歸零")
        XCTAssertEqual(UsageLog.weeklyIncrease(week(14, reset), now: at("2027-01-01T15:59:00Z")), 14)
        record(14, reset: reset, at: at("2027-01-01T15:59:00Z"))
        XCTAssertEqual(UsageLog.weeklyIncrease(week(16, reset), now: at("2027-01-01T16:30:00Z")), 2, "隔天以午夜前最後讀數為基準")
    }

    func testDailyIncreaseRebuildsFromLogAfterRestart() {
        let reset = at("2027-02-03T02:00:00Z")
        record(5, reset: reset, at: at("2027-01-30T15:50:00Z"))
        record(40, reset: reset, at: at("2027-01-31T03:00:00Z"))
        record(8, reset: reset, at: at("2027-01-31T04:00:00Z"))       // 歸零後第一筆已經用到 8，仍高於午夜基準 5
        record(15, reset: reset.addingTimeInterval(1), at: at("2027-01-31T05:00:00Z"))
        let now = at("2027-01-31T06:00:00Z")
        forgetBase(now)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(21, reset), now: now), 21, "重開 App 後仍從歸零（0）起算；歸零後第一筆的 8 點也是今天用的")
        XCTAssertEqual(UsageLog.weeklyIncrease(week(22, reset.addingTimeInterval(2)), now: now), 22, "重置時間差幾秒不算新週期")
    }

    /// 歸零後很久才有聊天室來查上限：基準要從讀數與紀錄補回來，不能從較晚的那一筆算起。
    func testDailyIncreaseCountsUsageBeforeFirstCheckAfterReset() {
        let reset = at("2027-03-03T02:00:00Z"), now = at("2027-02-28T06:00:00Z")   // 台北 14:00
        forgetBase(now)
        record(50, reset: reset, at: at("2027-02-27T15:50:00Z"))
        record(58, reset: reset, at: at("2027-02-28T03:00:00Z"))
        record(0, reset: reset, at: at("2027-02-28T04:00:00Z"))
        XCTAssertEqual(UsageLog.weeklyIncrease(week(12, reset), now: now), 12, "歸零後第一次查就已用 12")
        // 電腦睡著，連 0% 那一筆都沒讀到
        let later = at("2027-04-07T02:00:00Z"), day = at("2027-04-04T06:00:00Z")
        record(50, reset: later, at: at("2027-04-03T15:50:00Z"))
        record(58, reset: later, at: at("2027-04-04T03:00:00Z"))
        XCTAssertEqual(UsageLog.weeklyIncrease(week(12, later), now: day), 12, "歸零後第一筆讀數就是 12")
        forgetBase(day)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(12, later), now: day), 12, "重開 App 後從紀錄看出歸零，結果相同")
        // 睡著時跨過午夜：最後一筆是前一天傍晚的高用量
        let next = at("2027-05-05T02:00:00Z"), morning = at("2027-05-02T02:00:00Z")
        forgetBase(at("2027-05-01T04:00:00Z"))
        record(58, reset: next, at: at("2027-05-01T10:00:00Z"))
        forgetBase(morning)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(12, next), now: morning), 12)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(13, next), now: morning), 13)
    }

    /// 官方額外重置後，第一筆可能是 0% 而且沒有重置時間；使用者按完常會重開 codenv。
    func testDailyIncreaseSurvivesRestartAfterZeroWithoutResetTime() {
        let reset = at("2027-06-09T02:00:00Z"), now = at("2027-06-06T06:00:00Z")   // 台北 14:00
        record(50, reset: reset, at: at("2027-06-05T15:50:00Z"))
        record(58, reset: reset, at: at("2027-06-06T03:00:00Z"))
        record(0, reset: nil, at: at("2027-06-06T04:00:00Z"))
        forgetBase(now)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(12, reset), now: now), 12, "重開 App")
        // 重開後的第一筆已經寫進紀錄，之後再重開一次
        record(12, reset: reset, at: now)
        forgetBase(now)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(14, reset), now: now.addingTimeInterval(600)), 14, "重開兩次")
        // 歸零前用得很少（降幅不到 10 點），沒重開也要從 0 起算
        let low = at("2027-07-07T02:00:00Z"), noon = at("2027-07-04T04:00:00Z")
        record(3, reset: low, at: at("2027-07-03T15:50:00Z"))
        record(5, reset: low, at: at("2027-07-04T03:00:00Z"))
        record(0, reset: nil, at: noon)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(12, low), now: noon.addingTimeInterval(3600)), 12)
        // 有用量卻沒有重置時間不是歸零：跳過那筆，照原基準算
        let odd = at("2027-08-04T02:00:00Z"), later = at("2027-08-01T06:00:00Z")
        record(20, reset: odd, at: at("2027-07-31T15:50:00Z"))
        record(24, reset: nil, at: at("2027-08-01T04:00:00Z"))
        forgetBase(later)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(26, odd), now: later), 6)
    }

    /// 幾天前的歸零不能算成今天的：認不出是哪一期，只採計跟其他讀數一樣的時間範圍（午夜前兩小時起）。
    func testDailyIncreaseIgnoresOldZeroWithoutResetTime() {
        let next = at("2027-08-11T02:00:00Z"), day = at("2027-08-07T06:00:00Z")    // 台北 14:00
        record(0, reset: nil, at: at("2027-08-04T02:05:00Z"))
        forgetBase(day)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(30, next), now: day), 0, "幾天沒開，今天第一筆就是 30%")
        record(30, reset: next, at: at("2027-08-07T01:00:00Z"))
        forgetBase(day)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(33, next), now: day), 3, "從今天第一筆 30% 起算")
        // 有用量、沒有重置時間的舊列也一樣停在這條線，不會越過它去拿更舊的歸零
        let later = at("2027-09-08T02:00:00Z"), noon = at("2027-09-04T06:00:00Z")
        record(0, reset: nil, at: at("2027-09-01T02:05:00Z"))
        record(4, reset: nil, at: at("2027-09-02T02:05:00Z"))
        record(20, reset: later, at: at("2027-09-04T01:00:00Z"))
        forgetBase(noon)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(25, later), now: noon), 5)
        // 線內的歸零（前一晚 23:00）仍算
        let near = at("2027-10-06T02:00:00Z"), dawn = at("2027-10-03T01:00:00Z")
        record(0, reset: nil, at: at("2027-10-02T15:00:00Z"))
        forgetBase(dawn)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(7, near), now: dawn), 7)
    }

    /// 昨晚歸零後已經用了一些、但都還沒有重置時間：今天只算今天用的。
    func testDailyIncreaseExcludesLastNightUsageWithoutResetTime() {
        let reset = at("2027-11-10T02:00:00Z"), dawn = at("2027-11-07T01:00:00Z")   // 台北 09:00
        record(0, reset: nil, at: at("2027-11-06T15:00:00Z"))                        // 昨晚 23:00
        record(12, reset: nil, at: at("2027-11-06T15:50:00Z"))                       // 昨晚 23:50
        forgetBase(dawn)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(13, reset), now: dawn), 1)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(15, reset), now: dawn.addingTimeInterval(3600)), 3)
        // 今天才出現的沒有重置時間的列照舊跳過，再往前找到昨晚的起點
        record(14, reset: nil, at: at("2027-11-06T17:00:00Z"))
        forgetBase(dawn)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(15, reset), now: dawn), 3)
        // 昨晚的用量比現在高，是上一期的：認不出起點，從今天第一筆起算
        let next = at("2027-12-08T02:00:00Z"), morning = at("2027-12-05T01:00:00Z")
        record(0, reset: nil, at: at("2027-12-04T14:30:00Z"))
        record(58, reset: nil, at: at("2027-12-04T15:50:00Z"))
        forgetBase(morning)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(13, next), now: morning), 0)
    }

    // MARK: 按下 Claude 免費重置

    /// 重置時間跟著改的情況：新窗的用量全是今天的，重開 App 也一樣。
    func testDailyIncreaseAfterFreeResetWithNewResetTime() {
        let old = at("2028-01-08T17:00:00Z"), new = at("2028-01-12T06:00:00Z"), now = at("2028-01-05T09:00:00Z")   // 台北 17:00
        record(50, reset: old, at: at("2028-01-04T15:50:00Z"))
        record(58, reset: old, at: at("2028-01-05T04:00:00Z"))
        forgetBase(now)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(12, new), now: now), 12, "關著 App 按重置，重開後第一筆已用 12")
        record(12, reset: new, at: now)
        forgetBase(now)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(14, new), now: now.addingTimeInterval(600)), 14)
        // 用量沒變少，只是重置時間換了：不是歸零，不能把整週用量算成今天
        let shifted = at("2028-02-12T06:00:00Z"), noon = at("2028-02-05T04:00:00Z")
        record(58, reset: at("2028-02-08T17:00:00Z"), at: at("2028-02-05T03:00:00Z"))
        forgetBase(noon)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(59, shifted), now: noon), 0)
        // 讀數微降 1%、重置時間偏移一小時：是波動，不是歸零
        for (day, used, expected) in [("06", 57, 0), ("07", 49, 0), ("08", 48, 48)] {   // 少 10% 以上才當成歸零
            let time = at("2028-02-\(day)T04:00:00Z")
            let before = at("2028-02-14T\(day):00:00Z")     // 每天不同：跟上一筆一樣的讀數不會再寫一次
            record(58, reset: before, at: time.addingTimeInterval(-3600))
            forgetBase(time)
            XCTAssertEqual(UsageLog.weeklyIncrease(week(used, before.addingTimeInterval(3600)), now: time), expected, "58% → \(used)%")
        }
        // 只用了 3% 就按重置：有讀到 0% 就從 0 起算；關著 App、重開已用 2% 時跌幅不夠，少算那 2%
        let small = at("2028-02-10T04:00:00Z"), after = at("2028-02-17T04:00:00Z")
        record(3, reset: at("2028-02-15T17:00:00Z"), at: small.addingTimeInterval(-3600))
        forgetBase(small)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(2, after), now: small), 0)
        forgetBase(small)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(0, after), now: small), 0)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(4, after), now: small.addingTimeInterval(600)), 4, "0% 之後用的都算今天")
        record(0, reset: after, at: small)
        forgetBase(small)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(4, after), now: small.addingTimeInterval(600)), 4, "重開 App 也一樣")
        // 昨天的舊窗：分不出新窗哪些是昨天用的，照舊從今天第一筆起算
        let next = at("2028-03-12T06:00:00Z"), morning = at("2028-03-05T02:00:00Z")
        record(58, reset: at("2028-03-08T17:00:00Z"), at: at("2028-03-04T15:00:00Z"))
        forgetBase(morning)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(12, next), now: morning), 0)
    }

    /// 自然跨週：舊窗今天到期、新窗晚一週，新窗的用量全是今天的，不看跌了多少。
    func testDailyIncreaseCountsEverythingAfterWeekRollsOver() {
        // 舊窗 5 分鐘前讀到、昨晚讀到都一樣：到期時間在今天
        for (day, minutes, before, used) in [("05", 5, 15, 6), ("08", 5, 8, 3), ("11", 5, 8, 20), ("14", 900, 8, 3)] {
            let old = at("2028-05-\(day)T04:00:00Z"), now = old.addingTimeInterval(300), new = old.addingTimeInterval(7 * 86400)
            record(before, reset: old, at: old.addingTimeInterval(-60 * Double(minutes)))
            forgetBase(now)
            XCTAssertEqual(UsageLog.weeklyIncrease(week(used, new), now: now), used, "\(before)% → \(used)%")
            record(used, reset: new, at: now)
            forgetBase(now)
            XCTAssertEqual(UsageLog.weeklyIncrease(week(used + 2, new), now: now.addingTimeInterval(600)), used + 2, "重開 App 也一樣")
        }
        // 舊窗到期了，但新時間只往後偏一小時：不是跨週
        let old = at("2028-06-05T04:00:00Z"), now = old.addingTimeInterval(300)
        record(58, reset: old, at: old.addingTimeInterval(-300))
        forgetBase(now)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(57, old.addingTimeInterval(3600)), now: now), 0)
        // 昨天就跨週了：分不出哪些是昨天用的，從今天第一筆起算
        let past = at("2028-07-04T04:00:00Z"), morning = at("2028-07-05T02:00:00Z")
        record(58, reset: past, at: past.addingTimeInterval(-300))
        forgetBase(morning)
        XCTAssertEqual(UsageLog.weeklyIncrease(week(6, past.addingTimeInterval(7 * 86400)), now: morning), 0)
    }

    /// 關著 App 提早重置、原到期時間過了才開：新窗是哪一天開始的，決定那些用量算不算今天。
    func testDailyIncreaseAfterOfflineEarlyResetDependsOnWhenTheNewWeekStarted() {
        // 台北 5/14 12:00 到期、12:05 開 App；最後一次讀到是 5/13 19:00
        let old = at("2029-05-14T04:00:00Z"), now = old.addingTimeInterval(300)
        record(80, reset: old, at: at("2029-05-13T11:00:00Z"))
        for (restarted, expected, note) in [
            ("2029-05-13T12:00:00Z", 0, "昨晚 20:00 重置：那 20% 分不出是哪天用的"),
            ("2029-05-13T15:50:00Z", 0, "昨晚 23:50 重置"),
            ("2029-05-13T16:01:00Z", 20, "今天 00:01 重置：全是今天用的"),
            ("2029-05-14T01:00:00Z", 20, "今天 09:00 重置：全是今天用的"),
            ("2029-05-14T04:00:00Z", 20, "沒有提早重置，今天自然跨週"),
        ] {
            forgetBase(now)
            XCTAssertEqual(UsageLog.weeklyIncrease(week(20, at(restarted).addingTimeInterval(7 * 86400)), now: now), expected, note)
        }
    }

    /// 舊窗不是今天到期的提早重置，和午夜前後差幾十秒的跨週。沒有可靠依據（舊窗還沒到期、用量也沒少一大截）就不算。
    func testDailyIncreaseWhenTheOldWeekDidNotEndToday() {
        for (old, read, before, now, restarted, used, expected, note) in [
            ("2029-06-15T04:00:00Z", "2029-06-13T11:00:00Z", 80, "2029-06-14T04:05:00Z", "2029-06-14T01:00:00Z", 20, 20, "舊窗明天才到期，今天 09:00 提早重置"),
            ("2029-07-07T04:00:00Z", "2029-07-06T11:00:00Z", 15, "2029-07-14T04:05:00Z", "2029-07-14T01:00:00Z", 20, 20, "舊窗上週就到期，新的一週今天 09:00 才開始"),
            ("2029-08-13T15:59:30Z", "2029-08-13T15:50:00Z", 15, "2029-08-13T17:00:00Z", "2029-08-13T16:00:00Z", 6, 6, "舊窗的到期時間讀成午夜前 30 秒"),
            ("2029-09-15T04:00:00Z", "2029-09-13T11:00:00Z", 8, "2029-09-14T04:05:00Z", "2029-09-14T01:00:00Z", 3, 0, "只少一點，舊窗也還沒到期：分不出是不是歸零"),
            ("2029-10-15T04:00:00Z", "2029-10-13T11:00:00Z", 58, "2029-10-14T04:05:00Z", "2029-10-14T01:00:00Z", 59, 0, "用量沒少，只是重置時間換了：不能把整週算成今天"),
            ("2029-11-07T04:00:00Z", "2029-11-06T11:00:00Z", 80, "2029-11-14T04:05:00Z", "2029-11-13T12:00:00Z", 20, 0, "上週就到期，新的一週昨晚開始"),
        ] {
            let time = at(now), reset = at(restarted).addingTimeInterval(7 * 86400)
            record(before, reset: at(old), at: at(read))
            forgetBase(time)
            XCTAssertEqual(UsageLog.weeklyIncrease(week(used, reset), now: time), expected, note)
            record(used, reset: reset, at: time)
            forgetBase(time)
            XCTAssertEqual(UsageLog.weeklyIncrease(week(used + 2, reset), now: time.addingTimeInterval(600)), expected + 2, "寫進第一筆後重開 App：" + note)
        }
    }

    /// 舊窗今天稍晚才到期，新窗卻在那之前就開始、用量也沒少一大截：分不出是不是歸零，寧可少算。
    /// 過了舊窗的到期時間才開（或重開）App，數字不能突然變成整週的用量。
    func testDailyIncreaseDoesNotJumpWhenTheOldWeekEndsLaterToday() {
        // 台北：舊窗 14:00 到期、新窗 09:00 開始；13:00 第一次讀到，14:05 重開 App
        for (day, eve, before, used, later) in [("05", "04", 58, 59, 60), ("12", "11", 8, 3, 5)] {
            let reset = at("2029-12-\(day)T01:00:00Z").addingTimeInterval(7 * 86400)
            let noon = at("2029-12-\(day)T05:00:00Z"), past = at("2029-12-\(day)T06:05:00Z")
            record(before, reset: at("2029-12-\(day)T06:00:00Z"), at: at("2029-12-\(eve)T11:00:00Z"))
            forgetBase(past)
            XCTAssertEqual(UsageLog.weeklyIncrease(week(later, reset), now: past), 0, "\(before)% → \(later)%，舊窗到期後才第一次開")
            forgetBase(noon)
            XCTAssertEqual(UsageLog.weeklyIncrease(week(used, reset), now: noon), 0, "\(before)% → \(used)%，舊窗到期前")
            record(used, reset: reset, at: noon)
            XCTAssertEqual(UsageLog.weeklyIncrease(week(later, reset), now: past), later - used, "沒重開 App")
            forgetBase(past)
            XCTAssertEqual(UsageLog.weeklyIncrease(week(later, reset), now: past), later - used, "過了舊窗到期時間重開 App")
        }
        // 對照：用量少一大截，重置時間卻往前換。提早重置只會往後換，這種（換方案、伺服器改數字）不算
        let morning = at("2029-12-19T04:05:00Z"), reset = at("2029-12-26T01:00:00Z")
        for (old, expected) in [("2029-12-26T03:00:00Z", 0), ("2029-12-25T23:00:00Z", 20)] {
            record(80, reset: at(old), at: at("2029-12-18T\(expected == 0 ? "11" : "12"):00:00Z"))
            forgetBase(morning)
            XCTAssertEqual(UsageLog.weeklyIncrease(week(20, reset), now: morning), expected, "舊的重置時間 \(old)")
        }
    }

    /// F12、側欄與快照：歸零後三種重置時間都顯示新數字，不標舊；沒讀到新數字時標舊。
    func testFreeResetShowsNewNumbersEverywhere() throws {
        let now = at("2026-12-24T04:00:00Z"), old = at("2026-12-25T17:00:00Z")
        func monitor(used: Int, reset: Date?, readAt: Date) -> UsageMonitor {
            let m = UsageMonitor.makeForUnitTest()
            m.buckets = UsageMonitor.ensuringFiveHourBucket([UsageBucket(label: "每週", used: used, resets: "", resetAt: reset)])
            m.setReadMetadataForTest(claudeReadAt: readAt)
            return m
        }
        func shown(_ m: UsageMonitor) throws -> (side: Int?, stale: String?, five: Bool, snapshot: Int?) {
            let group = try XCTUnwrap(m.glanceGroups(now: now, cycleMinutes: 5).first { $0.key == "cc" })
            let week = group.items.compactMap(\.bucket).first { $0.label == "每週" }
            let pool = (UsageSnapshotWriter.buildPayload(monitor: m, now: now)["pools"] as? [[String: Any]])?.first { $0["id"] as? String == "claude" }
            let saved = (pool?["buckets"] as? [[String: Any]])?.first { $0["label"] as? String == "每週" }
            return (week?.isExpiredReset == true ? nil : week?.remaining, group.staleText,
                    m.buckets.first { $0.label == "5 小時" }?.isNotStarted == true, saved?["remaining_pct"] as? Int)
        }
        for reset in [old, at("2026-12-31T04:00:00Z"), nil] {
            let after = try shown(monitor(used: 0, reset: reset, readAt: now))
            XCTAssertEqual([after.side, after.snapshot], [100, 100])
            XCTAssertNil(after.stale)
            XCTAssertTrue(after.five, "5 小時窗沒在計時，不寫成剩 100%")
        }
        let missed = try shown(monitor(used: 98, reset: old, readAt: now.addingTimeInterval(-3600)))
        XCTAssertNotNil(missed.stale, "按了之後一直沒讀到新數字，舊的 2% 要標舊")
    }

    // MARK: 合計要說出含有很久沒更新的帳號

    func testAgyTotalSaysItIncludesOldReadings() throws {
        let now = at("2026-12-22T14:00:00Z"), reset = at("2026-12-26T15:00:00Z")
        func account(_ name: String, hours: Double, weekHours: Double? = nil) -> AgySwapAccountDisplay {
            func ago(_ h: Double) -> Date { now.addingTimeInterval(-h * 3600) }
            return AgySwapAccountDisplay(name: name, isActive: name == "alpha", state: .live, readAt: ago(hours), ageText: "", buckets: [
                UsageBucket(label: "Gemini 每週", used: 20, resets: "", resetAt: reset, sampledAt: ago(weekHours ?? hours))], source: "syrtis")
        }
        let fresh = [account("alpha", hours: 0), account("beta", hours: 5)]
        XCTAssertNil(AgyTotalSummary.outdatedText(fresh, now: now))
        let mixed = fresh + [account("gamma", hours: 64), account("delta", hours: 0, weekHours: 70)]
        XCTAssertEqual(AgyTotalSummary.outdatedText(mixed, now: now), "含 2 個帳號一天前的讀數", "帳號剛更新、但這個窗是舊的也算")
        let m = UsageMonitor.makeForUnitTest()
        m.agySwapMode = true
        m.agySwapAccounts = mixed
        XCTAssertTrue(m.agyGlanceGroup(now: now, cycleMinutes: 5).footer?.contains("一天前") == true)
        XCTAssertTrue(m.agyGlanceGroup(now: now, cycleMinutes: 5).footer?.contains("） 含 2") == true, "英文介面兩句之間要有空格")
        // 剛好一天不算舊；沒有任何讀數時間的要說不知道
        XCTAssertNil(AgyTotalSummary.outdatedText([account("alpha", hours: 24)], now: now))
        let timeless = AgySwapAccountDisplay(name: "zeta", isActive: false, state: .live, readAt: nil, ageText: "", buckets: [
            UsageBucket(label: "Gemini 每週", used: 20, resets: "", resetAt: reset)], source: "syrtis")
        XCTAssertEqual(AgyTotalSummary.outdatedText([timeless], now: now), "含 1 個帳號讀數時間不明")
        XCTAssertEqual(AgyTotalSummary.outdatedText(mixed + [timeless], now: now), "含 2 個帳號一天前的讀數｜含 1 個帳號讀數時間不明")
        XCTAssertEqual(UsageMonitor.agyAccountFreshness(timeless, now: now, cycleMinutes: 5).ageText, "時間不明")
        // 只有一個窗沒時間、或同時有過期重置窗、或另一窗是舊的：帳號列、合計、底列都要說
        let five = { (sampled: Date?, reset: Date) in UsageBucket(label: "Gemini 5 小時", used: 20, resets: "", resetAt: reset, sampledAt: sampled) }
        let passed = now.addingTimeInterval(-600)
        for (extra, dimmed, row, total) in [
            (five(now, reset), false, "時間不明", "含 1 個帳號讀數時間不明"),
            (five(nil, passed), true, "時間不明", "含 1 個帳號讀數時間不明"),
            (five(now.addingTimeInterval(-64 * 3600), reset), true, "64 小時前｜時間不明", "含 1 個帳號一天前的讀數｜含 1 個帳號讀數時間不明"),
        ] {
            let mixedTimes = AgySwapAccountDisplay(name: "eta", isActive: true, state: .live, readAt: nil, ageText: "",
                                                   buckets: timeless.buckets + [extra], source: "syrtis")
            let shown = UsageMonitor.agyAccountFreshness(mixedTimes, now: now, cycleMinutes: 5)
            XCTAssertEqual(shown.ageText, row)
            XCTAssertEqual(shown.freshness.isDimmed, dimmed)
            XCTAssertEqual(AgyTotalSummary.outdatedText([mixedTimes], now: now), total)
            m.agySwapAccounts = [mixedTimes]
            let group = m.agyGlanceGroup(now: now, cycleMinutes: 5)
            XCTAssertTrue(group.footer?.contains(total) == true, "底列：\(group.footer ?? "")")
            XCTAssertFalse(group.staleText?.contains("不明") == true, "時間不明不能說成資料已過期")
        }
        // 帳號列原本就有標：變暗並寫多久前
        let row = UsageMonitor.agyAccountFreshness(mixed[2], now: now, cycleMinutes: 5)
        XCTAssertTrue(row.freshness.isDimmed)
        XCTAssertEqual(row.ageText, "64 小時前")
    }

    /// 300pt 寬的 agy 卡片：提醒在標題下方，中英文都不擠標題。設 CODENV_F12_SHOT_DIR（只准 /private/tmp/codenv-test/ 底下）就存圖。
    @MainActor func testAgyTotalReminderDoesNotSqueezeTitle() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/i18n/en.json")
        let en = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: String])
        func height(_ title: String, _ outdated: String?) -> CGFloat {
            NSHostingView(rootView: AgyTotalHeader(title: title, outdated: outdated).environment(\.uiScale, 1).frame(width: 276)).fittingSize.height
        }
        func english(_ key: String, _ value: String) throws -> String { try XCTUnwrap(en[key]).replacingOccurrences(of: "%@", with: value) }
        let title = try english("%@（依方案加權）", english("%@ 帳號合計", "12")), old = try english("含 %@ 個帳號一天前的讀數", "12")
        let both = try old + "｜" + english("含 %@ 個帳號讀數時間不明", "12")
        let line = height("A", nil)
        for (name, title, outdated, lines) in [("中文", "12 帳號合計（依方案加權）", "含 12 個帳號一天前的讀數", 1), ("英文", title, old, 1), ("英文兩種", title, both, 2)] {
            XCTAssertEqual(height(title, nil), line, accuracy: 1, "\(name)：標題一行放得下")
            XCTAssertLessThanOrEqual(height(title, outdated) - line, CGFloat(lines) * 14 + 2, "\(name)：提醒最多 \(lines) 行")
        }

        guard let raw = ProcessInfo.processInfo.environment["CODENV_F12_SHOT_DIR"] else { return }
        let dir = URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL
        let root = URL(fileURLWithPath: "/private/tmp/codenv-test").resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard dir.path.hasPrefix(root) else { return XCTFail("存圖位置不對：\(dir.path)") }
        let now = UsageMonitor.effectiveNow()
        let m = UsageMonitor.makeForUnitTest()
        m.agySwapMode = true
        m.agySwapAccounts = [("alpha", 0.0, 92), ("beta", 64.0, 5), ("gamma", 70.0, 0)].map { name, hours, used in
            let read = now.addingTimeInterval(-hours * 3600)
            return AgySwapAccountDisplay(name: name, isActive: name == "alpha", state: .live, readAt: read, ageText: "", buckets: ["Gemini", "Claude"].map {
                UsageBucket(label: "\($0) \(L("每週"))", used: used, resets: "", resetAt: now.addingTimeInterval(200_000), sampledAt: read) }, source: "syrtis")
        }
        let width = UsageFullPage.width(columns: 1, scale: 1)
        let host = NSHostingView(rootView: UsageFullPage(m: m, scroll: false, onlyPool: .gemini).environment(\.uiScale, 1).environment(\.colorScheme, .dark)
            .background(Color(white: 0.13)))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(x: 0, y: 0, width: width, height: 900)
        host.layoutSubtreeIfNeeded()
        host.setFrameSize(NSSize(width: width, height: min(900, host.fittingSize.height)))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent("agy-total-\(I18n.lang).png"))
    }

    // MARK: 快照寫出各窗自己的採樣時間

    func testSnapshotWritesPerWindowSampleTimeForSyrtis() throws {
        let now = at("2026-12-31T04:00:00Z"), reset = at("2027-01-03T02:00:00Z")
        func bucket(_ label: String, _ sampled: Date?) -> UsageBucket { UsageBucket(label: label, used: 20, resets: "", resetAt: reset, sampledAt: sampled) }
        let monitor = UsageMonitor.makeForUnitTest()
        monitor.agySwapMode = true
        monitor.agySwapAccounts = [
            AgySwapAccountDisplay(name: "alpha", isActive: true, state: .live, readAt: now, ageText: "", buckets: [bucket("Gemini 每週", nil)], source: "mac"),
            AgySwapAccountDisplay(name: "beta", isActive: false, state: .live, readAt: now, ageText: "",
                                  buckets: [bucket("Gemini 5 小時", now), bucket("Gemini 每週", now.addingTimeInterval(-45 * 60))], source: "syrtis")]
        let payload = UsageSnapshotWriter.buildPayload(monitor: monitor, now: now)
        XCTAssertEqual(payload["schema_version"] as? Int, 1, "只加選填欄位，版本不變")
        let pool = try XCTUnwrap((payload["pools"] as? [[String: Any]])?.first { $0["id"] as? String == "agy-accounts" })
        let accounts = try XCTUnwrap(pool["accounts"] as? [[String: Any]])
        func sampled(_ name: String) -> [String?] {
            (accounts.first { $0["name"] as? String == name }?["buckets"] as? [[String: Any]] ?? []).map { $0["sampled_at"] as? String }
        }
        XCTAssertEqual(sampled("beta"), ["2026-12-31T04:00:00Z", "2026-12-31T03:15:00Z"])
        XCTAssertEqual(sampled("alpha"), [nil], "agy 直接查到的沿用帳號的 read_at")
    }

    // MARK: 第 1 條：衝刺檢查一直失敗

    /// 走 SprintRunner 實際用的入口：每 20 秒一輪、模型每次都失敗，五小時會叫幾次模型。
    func testSprintJudgeStopsCallingModelAfterRepeatedFailures() {
        var st = SprintState()
        st.phase = "running"; st.convID = "chat"
        let start = at("2026-12-31T14:00:00Z")
        var now = start, calls: [TimeInterval] = [], events: [String] = []
        let judge = SprintJudge(read: { st }, update: { $0(&st) }, sandboxed: { false },
                                call: { _, _, done in calls.append(now.timeIntervalSince(start)); done(nil, "") },
                                clock: { now }, log: { events.append($0) })
        XCTAssertFalse(SprintCheck.mayNudge(st, counts: .init(), sandboxed: false, now: now), "檢查正常時要等結果")
        for tick in stride(from: 0.0, to: 5 * 3600, by: 20) {
            now = start.addingTimeInterval(tick)
            judge.judge(roundID: "r1", last: "", tools: []) { XCTAssertNil($0) }
        }
        XCTAssertEqual(calls, [0, 60, 180, 420, 900])
        XCTAssertEqual(events.count, 1)
        XCTAssertTrue(SprintCheck.mayNudge(st, counts: .init(), sandboxed: false, now: now), "停用檢查後，閒置照樣提醒")
        XCTAssertFalse(SprintCheck.mayNudge(st, counts: .init(background: 1), sandboxed: false, now: now))
    }

    func testSprintJudgeIgnoresOverlapAndFinishedSprint() {
        var st = SprintState()
        st.phase = "running"; st.convID = "chat"
        var pending: [(SprintCheck.Verdict?, String) -> Void] = [], results = 0
        let now = at("2026-12-31T14:00:00Z")
        let judge = SprintJudge(read: { st }, update: { $0(&st) }, sandboxed: { false }, call: { _, _, done in pending.append(done) }, clock: { now }, log: { _ in })
        for _ in 0..<3 { judge.judge(roundID: "r1", last: "", tools: []) { _ in results += 1 } }
        XCTAssertEqual(pending.count, 1, "同一輪還沒回來不重複叫")
        pending[0](nil, "")
        XCTAssertEqual(st.checkFailures, 1)
        st.checkRetryAt = nil
        judge.judge(roundID: "r2", last: "", tools: []) { _ in results += 1 }
        st = SprintState()
        st.phase = "running"; st.convID = "other"
        pending[1](nil, "")
        XCTAssertNil(st.checkFailures, "換了一次衝刺，上一次的失敗不算進來")
        XCTAssertEqual(results, 2)
    }

    /// 照 SprintRunner 每 20 秒一輪，模型每次都失敗、背景有一個工作：算五小時會叫幾次模型。
    func testSprintCheckFailuresBackOffAndStop() throws {
        var st = SprintState()
        st.phase = "running"
        let start = at("2026-12-31T14:00:00Z")      // 台北 22:00，跨年
        var calls: [TimeInterval] = [], events = 0
        for tick in stride(from: 0.0, to: 5 * 3600, by: 20) {
            let now = start.addingTimeInterval(tick)
            guard !SprintCheck.isPaused(st, now: now) else { continue }
            calls.append(tick)
            if SprintCheck.noteFailure(&st, now: now) { events += 1 }
        }
        XCTAssertEqual(calls, [0, 60, 180, 420, 900], "退避 1、2、4、8 分鐘，五次後停用")
        XCTAssertEqual(events, 1, "只記一筆事件")
        XCTAssertFalse(SprintCheck.noteFailure(&st, now: start.addingTimeInterval(20000)))
        XCTAssertEqual(st.phase, "running", "停用檢查不影響衝刺")
        XCTAssertTrue(SprintCheck.shouldNudgeIdle(checkedRound: nil, nudgeRound: nil, counts: .init(), paused: true), "停用後閒置照樣提醒")
        XCTAssertFalse(SprintCheck.shouldNudgeIdle(checkedRound: nil, nudgeRound: nil, counts: .init(background: 1), paused: true))
        XCTAssertFalse(SprintCheck.shouldNudgeIdle(checkedRound: nil, nudgeRound: nil, counts: .init()), "檢查正常時仍要等結果")
        let old = try JSONEncoder().encode(SprintState())
        XCTAssertNil(try JSONDecoder().decode(SprintState.self, from: old).checkFailures, "舊存檔沒有這兩欄也讀得回來")
        XCTAssertFalse(SprintCheck.isPaused(SprintState(), now: start), "下一次衝刺重新開始算")
    }

    // MARK: 額度喚醒的接線與兩道上限

    func testWorkspaceConnectsQuotaWakesToDefaultAccountReadings() {
        let dir = ClaudeTestRoots.unitRoot!.appendingPathComponent("wire-\(UUID().uuidString)")
        let workspace = Workspace(store: Store(directory: dir), theme: theme)
        let wakes = QuotaWakeStore(fileURL: dir.appendingPathComponent("wakes.json"))
        workspace.quotaWakes = wakes
        defer { ClaudeAccountUsage.shared.invalidate(nil) }
        let hit = Date().addingTimeInterval(-600), later = Date().addingTimeInterval(7200)
        func feed(_ five: Int) {
            ClaudeAccountUsage.shared.beginDefault()([
                ClaudeUsageWindow(name: "session", usedPercent: five, resetAt: later, sourceTimeZone: nil),
                ClaudeUsageWindow(name: "week (all models)", usedPercent: 10, resetAt: later, sourceTimeZone: nil)])
        }
        feed(100)
        XCTAssertEqual(wakes.fiveHourUsed(Date()), 100, "撞限時記得下用量")
        let rec = QuotaWakeRecord(conversationID: UUID(), role: .commander, resetAt: later, wakeAt: later, attempts: 0, lastHitAt: hit, used: 100)
        XCTAssertFalse(wakes.wasZeroed(rec, Date()))
        feed(0)
        XCTAssertTrue(wakes.wasZeroed(rec, Date()), "歸零後能提早接續")
    }

    func testManyChatsWakingTogetherAreStaggeredAndStopAtTwo() {
        let hit = at("2026-12-31T14:00:00Z")
        let file = ClaudeTestRoots.unitRoot!.appendingPathComponent("wakes-\(UUID().uuidString).json")
        let store = QuotaWakeStore(fileURL: file, nowProvider: { hit }, defaultTimeZoneProvider: { TimeZone(identifier: "Asia/Taipei")! })
        var sent: [UUID] = []
        store.roleOf = { _ in .commander }
        store.preflight = { _ in .ready }
        store.deliver = { id, _ in sent.append(id); return true }
        store.fiveHourUsed = { _ in 100 }
        store.wasZeroed = { _, _ in true }
        func event(_ reset: String) -> [String: Any] {
            ["type": "assistant", "isApiErrorMessage": true, "error": "rate_limit", "apiErrorStatus": 429,
             "message": ["model": "<synthetic>", "role": "assistant", "content": [["type": "text", "text": "You've hit your 5-hour limit · resets \(reset) (Asia/Taipei)"]]]]
        }
        let ids = [UUID(), UUID(), UUID()]
        for id in ids { guard case .scheduled = store.handleRateLimitEvent(event("2am"), for: id, now: hit) else { return XCTFail("應排程") } }
        let zero = hit.addingTimeInterval(600)
        for (seconds, total) in [(0, 1), (15, 1), (30, 2), (45, 2), (60, 3)] {
            _ = store.tick(now: zero.addingTimeInterval(TimeInterval(seconds)))
            XCTAssertEqual(sent.count, total, "歸零後第 \(seconds) 秒")
        }
        XCTAssertEqual(Set(sent), Set(ids))
        // 第二次（照原訂時間）之後再撞限：不排程，有歸零證據也不送
        let id = ids[0]
        guard case .scheduled = store.handleRateLimitEvent(event("2am"), for: id, now: zero.addingTimeInterval(120)) else { return XCTFail("第二次仍可排程") }
        XCTAssertEqual(store.tick(now: at("2026-12-31T18:02:00Z")), [id])
        XCTAssertEqual(store.record(for: id)?.attempts, QuotaWakeStore.maxAttempts)
        let third = at("2026-12-31T18:30:00Z")
        guard case .exhausted = store.handleRateLimitEvent(event("7am"), for: id, now: third) else { return XCTFail("達 2 次就不再排程") }
        XCTAssertEqual(store.tick(now: third.addingTimeInterval(3600)), [])
        XCTAssertEqual(sent.filter { $0 == id }.count, 2)
    }

    /// 第一格送出後馬上重開 App，第二格仍要等滿 30 秒。
    func testStaggerSurvivesRestart() {
        let hit = at("2026-12-31T14:00:00Z")
        let file = ClaudeTestRoots.unitRoot!.appendingPathComponent("wakes-\(UUID().uuidString).json")
        var clock = hit, sent = 0
        func make() -> QuotaWakeStore {
            let s = QuotaWakeStore(fileURL: file, nowProvider: { clock }, defaultTimeZoneProvider: { TimeZone(identifier: "Asia/Taipei")! })
            s.roleOf = { _ in .commander }
            s.preflight = { _ in .ready }
            s.deliver = { _, _ in sent += 1; return true }
            s.fiveHourUsed = { _ in 100 }
            s.wasZeroed = { _, _ in true }
            return s
        }
        let event: [String: Any] = ["type": "assistant", "isApiErrorMessage": true, "error": "rate_limit", "apiErrorStatus": 429,
            "message": ["model": "<synthetic>", "role": "assistant", "content": [["type": "text", "text": "You've hit your 5-hour limit · resets 2am (Asia/Taipei)"]]]]
        var store = make()
        for _ in 0..<2 { guard case .scheduled = store.handleRateLimitEvent(event, for: UUID(), now: hit) else { return XCTFail("應排程") } }
        clock = hit.addingTimeInterval(600)
        XCTAssertEqual(store.tick(now: clock).count, 1)
        clock += 5
        store = make()
        XCTAssertEqual(store.tick(now: clock), [], "重開 5 秒後")
        XCTAssertEqual(sent, 1)
        clock += 25
        XCTAssertEqual(store.tick(now: clock).count, 1, "滿 30 秒照送")
        // 時鐘往回調：存檔的送出時間在未來，不能因此一直不送
        guard case .scheduled = store.handleRateLimitEvent(event, for: UUID(), now: clock) else { return XCTFail("應排程") }
        clock = hit.addingTimeInterval(60)
        store = make()
        XCTAssertEqual(store.tick(now: clock).count, 1)
    }

    /// 送出前那一道：存檔裡已用 2 次卻還有到點的排程（舊檔或中途被改），也不能送。
    func testDueWakeWithTwoAttemptsIsNotSent() throws {
        let hit = at("2026-12-31T14:00:00Z"), due = at("2026-12-31T18:02:00Z"), id = UUID()
        for (attempts, expected) in [(1, 1), (2, 0)] {
            let file = ClaudeTestRoots.unitRoot!.appendingPathComponent("wakes-\(UUID().uuidString).json")
            func make() -> QuotaWakeStore {
                QuotaWakeStore(fileURL: file, nowProvider: { hit }, defaultTimeZoneProvider: { TimeZone(identifier: "Asia/Taipei")! })
            }
            let first = make()
            first.roleOf = { _ in .commander }
            let event: [String: Any] = ["type": "assistant", "isApiErrorMessage": true, "error": "rate_limit", "apiErrorStatus": 429,
                "message": ["model": "<synthetic>", "role": "assistant", "content": [["type": "text", "text": "You've hit your 5-hour limit · resets 2am (Asia/Taipei)"]]]]
            guard case .scheduled = first.handleRateLimitEvent(event, for: id, now: hit) else { return XCTFail("應排程") }
            var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            var records = try XCTUnwrap(root["records"] as? [[String: Any]])
            records[0]["attempts"] = attempts
            root["records"] = records
            try JSONSerialization.data(withJSONObject: root).write(to: file)
            let store = make()
            var sent = 0
            store.roleOf = { _ in .commander }
            store.preflight = { _ in .ready }
            store.deliver = { _, _ in sent += 1; return true }
            XCTAssertEqual(store.record(for: id)?.attempts, attempts)
            _ = store.tick(now: due)
            XCTAssertEqual(sent, expected, "已用 \(attempts) 次")
        }
    }

    // MARK: 備援帳號停用、移除或需要重新登入

    private var theme: Theme {
        let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        return Theme(font: font, boldFont: font, lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark)
    }

    /// 帳號目錄照正式規則建（0700、登記身分），不需要 CLI。
    private func makeAccount() throws -> ClaudeAccount {
        let id = UUID(), parent = ClaudeEnvironment.parent
        func node(_ path: String) throws -> ClaudeAccount.Node {
            var st = stat()
            guard lstat(path, &st) == 0 else { throw CocoaError(.fileNoSuchFile) }
            return .init(device: UInt64(st.st_dev), inode: st.st_ino)
        }
        let root = parent + "/" + id.uuidString
        for path in [root, root + "/projects"] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        var account = ClaudeAccount(id: id, name: "backup", configDirectory: root)
        account.rootIdentity = .init(parent: try node(parent), root: try node(root), projects: try node(root + "/projects"), links: [:])
        return account
    }

    private struct Fixture { let store: Store, workspace: Workspace, pane: ChatPane, id: UUID, account: ClaudeAccount }

    /// 預設帳號的格子，備援三個開關全開，今日合計已到上限。
    private func overBudget(_ change: (Store, ClaudeAccount) -> Void = { _, _ in }) throws -> Fixture {
        _ = NSApplication.shared
        let dir = ClaudeTestRoots.unitRoot!.appendingPathComponent("fallback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = Store(directory: dir), account = try makeAccount()
        let project = Project(name: "test", path: dir.path)
        var c = Conversation(projectID: project.id, title: "test")
        c.permissionMode = "default"
        c.claudeFallbackID = account.id
        c.fallbackWeekly = true; c.fallbackFive = true; c.fallbackDaily = true
        store.projects = [project]
        store.conversations = [c]
        let workspace = Workspace(store: store, theme: theme)
        store.claudeAccounts = [account]        // 開啟時的登入檢查需要真的 CLI，這裡不測，所以建好再登記
        change(store, account)
        let pane = try XCTUnwrap(workspace.pane(for: c) as? ChatPane)
        let reset = Date().addingTimeInterval(3 * 86400 + Double.random(in: 1000...80000))
        _ = UsageLog.weeklyIncrease(week(0, reset), now: Date())
        ClaudeAccountUsage.shared.beginDefault()([week(MaxWindow.dailyPoints, reset)])
        XCTAssertTrue(pane.reachedBudget(try XCTUnwrap(store.conversation(c.id)), ClaudeAccountUsage.shared.snapshot(for: nil), now: Date()), "測試前提：今日已到上限")
        return Fixture(store: store, workspace: workspace, pane: pane, id: c.id, account: account)
    }

    /// 四條會出聲的路都走一次：送訊息前、30 秒巡檢、撞每週限額、撞 5 小時限額。回傳出現的提示。
    private func noticesFromEveryPath(_ f: Fixture) -> [String] {
        let before = f.pane.modelSelectionProbeNotices.count
        XCTAssertFalse(f.pane.holdsForDailyBudget(), "沒切出去就不能扣住訊息")
        if let i = f.store.conversations.firstIndex(where: { $0.id == f.id }) {
            for _ in 0..<4 { f.store.conversations[i].noteMove(Date()) }      // 已到每日切換上限，巡檢會提示
        }
        f.pane.checkMaxQuota()
        f.pane.restoreFallback()
        f.pane.session.onQuotaResult?()
        f.pane.session.onFiveHourResult?(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        return Array(f.pane.modelSelectionProbeNotices.dropFirst(before))
    }

    func testUnavailableFallbackStaysSilentAndKeepsSettings() throws {
        defer { ClaudeAccountUsage.shared.invalidate(nil) }
        let cases: [(String, (Store, ClaudeAccount) -> Void)] = [
            ("帳號已停用", { store, _ in store.claudeAccounts[0].disabled = true }),
            ("帳號已移除", { store, _ in store.claudeAccounts = [] }),
            ("帳號需要重新登入", { store, account in store.claudeAccountManager.loginCheckFailed(account.id, error: nil) })
        ]
        for (reason, change) in cases {
            let f = try overBudget(change)
            defer { f.pane.session.terminate() }
            XCTAssertEqual(f.store.claudeAccountManager.fallbackUnavailable(f.account.id), reason)
            XCTAssertEqual(noticesFromEveryPath(f), [], reason)
            let c = try XCTUnwrap(f.store.conversation(f.id))
            XCTAssertEqual(c.claudeFallbackID, f.account.id, "使用者的設定不動")
            XCTAssertEqual([c.fallbackWeekly, c.fallbackFive, c.fallbackDaily], [true, true, true])
            XCTAssertNil(c.claudeAccountID)
            XCTAssertNil(c.maxTrip)
        }
    }

    func testUsableFallbackStillPromptsAndRecoversAfterReenable() throws {
        defer { ClaudeAccountUsage.shared.invalidate(nil) }
        let f = try overBudget { store, _ in store.claudeAccounts[0].disabled = true }
        defer { f.pane.session.terminate() }
        XCTAssertFalse(f.pane.holdsForDailyBudget())
        XCTAssertEqual(f.pane.modelSelectionProbeNotices, [])
        f.store.claudeAccounts[0].disabled = false
        XCTAssertNil(f.store.claudeAccountManager.fallbackUnavailable(f.account.id), "還在確認登入時照舊當成可用")
        XCTAssertFalse(f.pane.holdsForDailyBudget())
        XCTAssertTrue(f.pane.modelSelectionProbeNotices.contains { $0.contains("今日合計") }, "重新啟用後恢復原行為")
        XCTAssertTrue(noticesFromEveryPath(f).contains { $0.contains("自動切") }, "有效帳號照舊提示")
    }

    func testTripCanReturnAfterItsAccountIsDisabled() throws {
        defer { ClaudeAccountUsage.shared.invalidate(nil) }
        let f = try overBudget()
        defer { f.pane.session.terminate() }
        let manager = f.store.claudeAccountManager
        f.store.conversations[0].claudeAccountID = f.account.id
        f.store.conversations[0].claudeHistoryExpected = true
        f.store.conversations[0].claudeFallbackID = nil
        f.store.conversations[0].maxTrip = MaxTrip(target: f.account.id, session: f.store.conversations[0].claudeSession, window: .weekly,
                                                   left: Date().addingTimeInterval(-3600), reset: Date().addingTimeInterval(-60))
        f.store.claudeAccounts[0].disabled = true
        let c = f.store.conversations[0]
        let url = try f.store.accountTranscript(c, leaving: true)
        XCTAssertTrue(url.path.hasPrefix(f.account.configDirectory))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data("{}\n".utf8).write(to: url)
        XCTAssertNil(manager.selectionBlockReason(conversationID: f.id, allowTransfer: true, leaving: true), "停用後仍能把對話帶回預設帳號")
        XCTAssertNotNil(manager.selectionBlockReason(conversationID: f.id, allowTransfer: true), "停用帳號不能當成一般帳號使用")
        XCTAssertThrowsError(try f.store.accountTranscript(c))
        // 從模型選單手動切回：會走到「確認後搬過去」，不是被當成一般改綁拒絕（這裡按取消，不真的搬）
        f.pane.session.claudeAccountID = f.account.id
        var asked: [String] = []
        XCTAssertNil(f.pane.selectClaudeAccount(nil) { asked.append($0); return false })
        XCTAssertEqual(asked, ["預設"])
        XCTAssertEqual(f.store.conversation(f.id)?.claudeAccountID, f.account.id, "取消就不變")
        // 從停用帳號切到另一個額外帳號：拒絕，不詢問也不改綁
        let other = try makeAccount()
        f.store.claudeAccounts.append(other)
        XCTAssertTrue(f.pane.selectClaudeAccount(other.id) { asked.append($0); return true }?.contains("只能切回預設帳號") == true)
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(f.store.conversation(f.id)?.claudeAccountID, f.account.id)
        // 目錄被換掉：即使是要離開也拒絕，不從不明目錄搬對話；要說得出原因，也不能只改綁不搬紀錄
        f.store.claudeAccounts[0].rootIdentity = other.rootIdentity
        let reason = f.pane.selectClaudeAccount(nil) { asked.append($0); return true }
        XCTAssertTrue(reason?.contains("歷史目錄或檔案異常") == true, reason ?? "nil")
        XCTAssertNotNil(manager.select(conversationID: f.id, accountID: nil), "一般改綁這條路也不放行")
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(f.store.conversation(f.id)?.claudeAccountID, f.account.id)
        XCTAssertEqual(try Data(contentsOf: url), Data("{}\n".utf8))
        XCTAssertThrowsError(try f.store.accountTranscript(c, leaving: true))
        XCTAssertNotNil(manager.selectionBlockReason(conversationID: f.id, allowTransfer: true, leaving: true))
    }

    /// 確認後真的搬：從停用帳號搬回預設帳號。登入檢查要執行 Claude 程式，單測不跑；從登入確認之後那一段開始測。
    func testMovingHistoryBackFromDisabledAccountKeepsBothCopies() throws {
        defer { ClaudeAccountUsage.shared.invalidate(nil) }
        let f = try overBudget()
        defer { f.pane.session.terminate() }
        f.store.conversations[0].claudeAccountID = f.account.id
        f.store.conversations[0].claudeHistoryExpected = true
        f.store.claudeAccounts[0].disabled = true
        f.pane.session.claudeAccountID = f.account.id
        let c = f.store.conversations[0], cwd = f.store.workingDirectory(for: c)
        let source = try f.store.accountTranscript(c, leaving: true), dest = Store.claudeTranscript(c.claudeSession, path: cwd)
        let old = Data("{\"n\":1}\n".utf8), all = Data((1...3000).map { "{\"n\":\($0),\"text\":\"對話\"}\n" }.joined().utf8)
        for (url, data) in [(source, all), (dest, old)] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: url)
        }
        let env = ClaudeEnvironment(root: ClaudeSessions.home.path, cwd: cwd, fingerprint: Data(), executable: "")
        func backups() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: dest.deletingLastPathComponent(), includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(dest.lastPathComponent + ".bak") }
        }
        // 目錄身分不符：不搬、不改綁、目標舊檔不動
        let identity = f.store.claudeAccounts[0].rootIdentity
        f.store.claudeAccounts[0].rootIdentity = try makeAccount().rootIdentity
        XCTAssertThrowsError(try f.pane.moveClaudeHistory(c, store: f.store, env: env, to: nil, automaticReturn: false))
        XCTAssertEqual(f.store.conversation(f.id)?.claudeAccountID, f.account.id)
        XCTAssertEqual(try Data(contentsOf: dest), old)
        XCTAssertEqual(try backups(), [])
        f.store.claudeAccounts[0].rootIdentity = identity

        try f.pane.moveClaudeHistory(c, store: f.store, env: env, to: nil, automaticReturn: false)
        XCTAssertEqual(try Data(contentsOf: dest), all, "整段搬到預設帳號")
        XCTAssertEqual(try Data(contentsOf: source), all, "來源保留")
        XCTAssertEqual(try backups().map { try Data(contentsOf: $0) }, [old], "目標原有的舊檔先備份")
        for moved in [f.store.conversation(f.id), Store(directory: f.store.directory).conversation(f.id)] {
            XCTAssertNil(try XCTUnwrap(moved).claudeAccountID, "改綁回預設帳號，重開也一樣")
            XCTAssertEqual(moved?.claudeSession, c.claudeSession)
            XCTAssertEqual(moved?.claudeHistoryExpected, true)
        }
        XCTAssertNil(f.pane.session.claudeAccountID)
        XCTAssertEqual(try f.store.accountTranscript(try XCTUnwrap(f.store.conversation(f.id))), dest)
    }

    // MARK: 5 小時窗不存在（Ultra）

    func testMissingFiveHourWindowIsNotUnknown() {
        let now = at("2026-12-31T04:00:00Z"), reset = at("2027-01-03T02:00:00Z")
        XCTAssertNil(snapshot(five: nil, week: 40, readAt: now, weekReset: reset).available(now, reserve: 25), "整個 5 小時窗不存在")
        XCTAssertNil(snapshot(five: 0, week: 40, readAt: now, weekReset: reset).available(now, reserve: 25), "0% 且沒有重置時間")
        XCTAssertNotNil(snapshot(five: 5, week: 40, readAt: now, weekReset: reset).available(now, reserve: 25), "有用量卻沒有重置時間仍是未知")
        XCTAssertNotNil(snapshot(five: 0, week: nil, readAt: now).available(now, reserve: 25), "每週窗缺漏仍是未知")
        XCTAssertNotNil(snapshot(five: nil, week: nil, readAt: now).available(now, reserve: 25), "什麼都沒讀到仍是未知")
        XCTAssertNotNil(snapshot(five: nil, week: 40, readAt: now, weekReset: reset, error: "無法取得", stale: true).available(now, reserve: 25))
        XCTAssertEqual(snapshot(five: nil, week: 80, readAt: now, weekReset: reset).available(now, reserve: 25), "每週剩餘低於 25%")
    }

    func testIdleFiveHourBucketShowsNoPercent() throws {
        let text = "Current session: 0% used\nCurrent week (all models): 10% used · day 5 of 7 · resets Jan 3 at 4am (Asia/Taipei)"
        let buckets = UsageMonitor.parse(text)
        let five = try XCTUnwrap(buckets.first { $0.label == "5 小時" })
        XCTAssertTrue(five.isNotStarted, "0% 且沒有重置時間：沒有計時中的 5 小時窗，不顯示成 100%")
        XCTAssertFalse(try XCTUnwrap(buckets.first { $0.label == "每週" }).isNotStarted)
        let style = ClaudeAccountUsageFormatting.windowRowStyle(
            for: ClaudeUsageWindow(name: "session", usedPercent: 0, resetAt: nil, sourceTimeZone: nil), dimmed: false)
        XCTAssertEqual(style.percentText, "—")
        XCTAssertFalse(style.resetInfo.text.contains("未知"), style.resetInfo.text)
    }

    // MARK: 第 7 條：不認得的行

    func testUnknownUsageLinesAreSkippedButBrokenWindowsStayUnknown() throws {
        let now = at("2026-12-31T04:00:00Z")
        let head = "You are currently using your subscription to power your Claude Code usage\n"
        let base = "Current session: 20% used · resets Dec 31 at 3pm (Asia/Taipei)\nCurrent week (all models): 40% used · resets Jan 3 at 10am (Asia/Taipei)"
        let extra = try XCTUnwrap(ClaudeUsageWindow.parse(base + "\nCurrent week (Sonnet only): 10% used · resets Jan 3 at 10am (Asia/Taipei)", now: now))
        XCTAssertEqual(extra.map(\.usedPercent), [20, 40])
        XCTAssertEqual(extra[1].resetAt, at("2027-01-03T02:00:00Z"))
        XCTAssertEqual(ClaudeUsageWindow.parse(head + "Usage counts half until Jan 3\n" + base, now: now)?.map(\.usedPercent), [20, 40])
        XCTAssertNil(ClaudeUsageWindow.parse("Model says:\n" + base, now: now), "沒有官方開頭的說明文字仍拒收")
        XCTAssertNil(ClaudeUsageWindow.parse(base.replacingOccurrences(of: "20% used", with: "n/a"), now: now), "5 小時那行壞掉不能當成沒有這個窗")
        XCTAssertNil(ClaudeUsageWindow.parse(base.replacingOccurrences(of: "40% used", with: "?"), now: now))
        XCTAssertNil(ClaudeUsageWindow.parse(base + "\n" + base, now: now), "重複窗口仍拒收")
    }

    // MARK: 第 11 條

    func testCodexAndCopilotCardsShowStaleReadings() throws {
        let now = at("2026-12-31T04:00:00Z")
        let monitor = UsageMonitor.makeForUnitTest()
        monitor.codexBuckets = [UsageBucket(label: "每週", used: 20, resets: "1/5 08:00", resetAt: now.addingTimeInterval(5 * 86400))]
        monitor.setReadMetadataForTest(claudeReadAt: now, codexReadAt: now.addingTimeInterval(-9 * 3600), copilotReadAt: now.addingTimeInterval(-60), codexError: "fetch_failed")
        XCTAssertEqual(monitor.poolFreshness(.codex, now: now, cycleMinutes: 5), .stale(minutes: 540))
        XCTAssertEqual(monitor.poolFreshness(.copilot, now: now, cycleMinutes: 5), .fresh)
        let group = try XCTUnwrap(monitor.glanceGroups(now: now, cycleMinutes: 5).first { $0.key == "codex" })
        XCTAssertEqual(group.staleText, "9 小時前")
        monitor.setReadMetadataForTest(codexReadAt: now)
        XCTAssertNil(monitor.glanceGroups(now: now, cycleMinutes: 5).first { $0.key == "codex" }?.staleText)
    }

    // MARK: 第 12 條

    func testSprintIgnoresPastResetAndKeepsPoolsApart() {
        let now = at("2026-12-31T15:59:40Z")
        func five(_ label: String = "5 小時", used: Int, reset: Date?) -> UsageBucket { UsageBucket(label: label, used: used, resets: "", resetAt: reset) }
        let past = SprintTarget.pick(claude: [five(used: 90, reset: now.addingTimeInterval(-40))], agy: [], codex: [], now: now)
        XCTAssertNil(past.at, "已過去的重置時間不能當目標")
        let next = now.addingTimeInterval(3600)
        XCTAssertEqual(SprintTarget.pick(claude: [five(used: 9, reset: next)], agy: [five("Gemini 5 小時", used: 1, reset: now.addingTimeInterval(60))], codex: [], now: now).at, next)
        // Ultra：Claude 沒有計時中的 5 小時窗，改盯 Codex；兩家標籤相同，不能拿 Claude 的 0% 去比
        let claude = five(used: 0, reset: nil), codex = five(used: 60, reset: next)
        let picked = SprintTarget.pick(claude: [claude], agy: [], codex: [codex], now: now)
        XCTAssertEqual(picked.label, "Codex 5 小時")
        XCTAssertEqual(picked.used, 60)
        var st = SprintState()
        st.targetReset = picked.at; st.baselineUsed = picked.used; st.watchLabel = picked.label
        func watched(_ codex: UsageBucket) -> UsageBucket? { SprintTarget.labeled(claude: [claude], agy: [], codex: [codex]).first { $0.label == st.watchLabel }?.bucket }
        XCTAssertFalse(SprintTarget.resetDetected(st, watched: watched(codex), now: now), "剛開始不能立刻收尾")
        XCTAssertTrue(SprintTarget.resetDetected(st, watched: watched(five(used: 2, reset: next)), now: now), "Codex 提早重置要偵測得到")
        XCTAssertTrue(SprintTarget.resetDetected(st, watched: nil, now: next))
    }

    // MARK: 第 13 條

    func testDailyHandoffIgnoresWindowPastItsReset() {
        let now = at("2026-12-31T16:30:00Z")
        func reason(_ reset: Date) -> String? { DailyHandoff.usageLowReason(in: [UsageBucket(label: "每週", used: 97, resets: "", resetAt: reset)], now: now) }
        XCTAssertNil(reason(now.addingTimeInterval(-60)), "重置已過，舊的 3% 不能擋")
        XCTAssertNotNil(reason(now.addingTimeInterval(60)))
    }

    // MARK: 第 14 條

    func testExpiredExtraAccountWindowShowsDash() {
        let now = at("2026-12-31T04:00:00Z")
        func text(_ reset: Date) -> String {
            ClaudeAccountUsageFormatting.windowRowStyle(
                for: ClaudeUsageWindow(name: "session", usedPercent: 97, resetAt: reset, sourceTimeZone: nil), dimmed: false, now: now).percentText
        }
        XCTAssertEqual(text(now.addingTimeInterval(-60)), "—")
        XCTAssertEqual(text(now.addingTimeInterval(60)), "3%")
    }
}
