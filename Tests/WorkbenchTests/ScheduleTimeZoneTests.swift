import XCTest
@testable import Workbench

/// 12/22 第二輪審查 6 區第 10 條：電腦換時區那天，每天的排程只能送一次，也不能整天漏掉。
final class ScheduleTimeZoneTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("schedule-tz-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func date(_ day: Int, _ h: Int, _ m: Int = 0, _ zone: TimeZone) -> Date {
        var c = Calendar(identifier: .gregorian); c.timeZone = zone
        return c.date(from: DateComponents(year: 2026, month: 12, day: day, hour: h, minute: m))!
    }

    /// 在 from 時區設好每天 09:00，換到 to 時區後每半小時檢查一次，回傳送出的當地時間（日-時:分）
    private func run(from: String, to: String, moveAt: Date, until end: Date, frequency: String = "daily") throws -> [String] {
        let a = TimeZone(identifier: from)!, b = TimeZone(identifier: to)!
        let file = dir.appendingPathComponent("\(UUID().uuidString).json")
        var s = WakeSchedule(conversation: UUID(), text: "x")
        s.frequency = frequency
        s.scheduleNext(after: date(22, 20, 0, a), zone: a)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try enc.encode([s]).write(to: file)
        let store = ScheduleStore(file: file)
        var sent: [String] = [], now = date(22, 20, 0, a)
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = b; f.dateFormat = "d-HH:mm"
        var clock = now
        store.deliver = { _, _, _ in sent.append(f.string(from: clock)); return nil }
        while now <= end {
            clock = now
            store.tick(now: now, zone: now < moveAt ? a : b)
            now = now.addingTimeInterval(1800)
        }
        return sent
    }

    func testWestwardMoveSendsOncePerDay() throws {
        let tw = TimeZone(identifier: "Asia/Taipei")!, uk = TimeZone(identifier: "Europe/London")!
        XCTAssertEqual(try run(from: "Asia/Taipei", to: "Europe/London", moveAt: date(22, 23, 0, tw), until: date(24, 12, 0, uk)),
                       ["23-09:00", "24-09:00"])
    }

    func testEastwardMoveNeitherSkipsNorDoubles() throws {
        let tw = TimeZone(identifier: "Asia/Taipei")!, uk = TimeZone(identifier: "Europe/London")!
        // 台北 23 日 10:00 才換時區：當地 09:00 已過，馬上補送一次，隔天照常
        XCTAssertEqual(try run(from: "Europe/London", to: "Asia/Taipei", moveAt: date(23, 10, 0, tw), until: date(24, 12, 0, tw)),
                       ["23-10:00", "24-09:00"])
        _ = uk
    }

    func testIntervalScheduleIsNotShifted() throws {
        var s = WakeSchedule(conversation: UUID(), text: "x")
        s.frequency = "interval"
        let tw = TimeZone(identifier: "Asia/Taipei")!
        s.scheduleNext(after: date(22, 20, 0, tw), zone: tw)
        let before = s.nextAt
        XCTAssertTrue(s.moveToZone(TimeZone(identifier: "Europe/London")!))
        XCTAssertEqual(s.nextAt, before)
    }

    /// 舊檔沒有 nextZone：讀得進來，時間不動，記下現在的時區
    func testOldFileWithoutZoneKeepsTime() throws {
        let tw = TimeZone(identifier: "Asia/Taipei")!
        var s = WakeSchedule(conversation: UUID(), text: "x")
        s.scheduleNext(after: date(22, 20, 0, tw), zone: tw)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        var o = try XCTUnwrap(JSONSerialization.jsonObject(with: enc.encode(s)) as? [String: Any])
        o["nextZone"] = nil
        let file = dir.appendingPathComponent("old.json")
        try JSONSerialization.data(withJSONObject: [o]).write(to: file)
        let store = ScheduleStore(file: file)
        XCTAssertEqual(store.items.count, 1)
        store.tick(now: date(22, 21, 0, tw), zone: tw)
        XCTAssertEqual(store.items.first?.nextAt, date(23, 9, 0, tw))
        XCTAssertEqual(store.items.first?.nextZone, "Asia/Taipei")
    }
}
