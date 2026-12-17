import Foundation

// 同一份案例分別編譯 main 與工作樹的 QuotaWakeStore。隔離正式日誌與時鐘。
enum ScheduleStore { static func now() -> Date { fatalError() } }
enum EventLog { static func log(_ category: String, _ message: String) {} }

let url = URL(fileURLWithPath: CommandLine.arguments[1])
let now = Date(timeIntervalSince1970: 1_800_000_000) // UTC 08:00
let id = UUID()
let event: [String: Any] = [
    "type": "assistant", "isApiErrorMessage": true, "error": "rate_limit", "apiErrorStatus": 429,
    "message": ["model": "<synthetic>", "role": "assistant",
                "content": [["type": "text", "text": "You've hit your 5-hour limit · resets 9:00am (UTC)"]]]
]
func load() -> QuotaWakeStore {
    let store = QuotaWakeStore(fileURL: url, nowProvider: { now }, defaultTimeZoneProvider: { TimeZone(secondsFromGMT: 0)! })
    store.wakeNotificationCenterOverride = NotificationCenter()
    store.roleOf = { _ in .commander }
    return store
}
let seed = load()
guard case .scheduled = seed.handleRateLimitEvent(event, for: id), let due = seed.record(for: id)?.wakeAt else { fatalError() }
let original = try Data(contentsOf: url)
for suspended in [true, false] {
    let store = load()
    store.suspended = suspended
    var calls = 0
    store.preflight = { key in
        precondition(key == id)
        calls += 1
        return .drop(reason: "聊天室不存在")
    }
    store.start()
    defer { store.stop() }
    precondition(store.records == seed.records)
    precondition(store.tick(now: due.addingTimeInterval(-1)).isEmpty && calls == 0)
    let unchanged = try Data(contentsOf: url)
    precondition(original == unchanged)
    precondition(store.tick(now: due).isEmpty)
    precondition(calls == (suspended ? 0 : 1))
    precondition(store.records.count == (suspended ? 1 : 0))
    precondition(load().records == store.records)
    print(due.timeIntervalSince1970, suspended, calls, store.records.count)
}
#if ACCOUNT_TEST
let other = load()
other.accountID = { _ in UUID() }
precondition(other.handleRateLimitEvent(event, for: id) == .ignoredIneligible)
precondition(other.records.isEmpty)
#endif

// 正常預設格先延後，再送一次。送出回呼必須已看得到落盤的次數。
let active = load()
guard case .scheduled = active.handleRateLimitEvent(event, for: id) else { fatalError() }
active.start()
defer { active.stop() }
active.preflight = { _ in .deferRetry(reason: "忙碌") }
precondition(active.tick(now: due).isEmpty && active.record(for: id)?.wakeAt == due)
active.preflight = { _ in .ready }
active.deliver = { key, message in
    precondition(key == id && load().record(for: id)?.attempts == 1)
    print(message)
    return true
}
precondition(active.tick(now: due) == [id])
precondition(load().tick(now: due).isEmpty && load().record(for: id)?.wakeAt == nil)
active.cancelAndReset(for: id, reason: "已完成")
precondition(load().records.isEmpty)
