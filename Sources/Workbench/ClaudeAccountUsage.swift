import Foundation
import Combine

struct ClaudeUsageWindow: Equatable {
    let name: String
    let usedPercent: Int
    let resetAt: Date?
    let sourceTimeZone: String?

    /// 5 小時窗 0% 且沒有重置時間：還沒開始計時，或方案（例如 Ultra）沒有這個限制。
    var isIdle: Bool { name == "session" && usedPercent == 0 && resetAt == nil }

    private static var loggedUnknown: Set<String> = []
    private static let logLock = NSLock()
    /// 官方加了新的行：略過並記一筆（每種只記一次；只留冒號前的窗口名稱）。
    private static func logUnknown(_ line: String) {
        let name = line.hasPrefix("Current ") ? String(line.prefix { $0 != ":" }.prefix(60)) : "其他說明文字"
        logLock.lock()
        let isNew = loggedUnknown.insert(name).inserted
        logLock.unlock()
        if isNew { EventLog.log("用量", "Claude /usage 有不認得的行，已略過：\(name)") }
    }

    // 5 小時與每週（all models）兩行讀不懂就整份不收；其他不認得的 Current 行略過。
    // 說明文字只有在官方開頭之後才容忍，避免把模型的回答當成用量。
    static func parse(_ text: String, now: Date) -> [Self]? {
        let pattern = #"^Current (session|week \((?:all models|Opus|Sonnet|Haiku|Fable)\)): (100|[1-9]?[0-9])% (used|remaining)(?: · (?:[0-9]+h(?: [0-9]+m)? of 5h|day [1-7] of 7))?(?: · resets ([A-Z][a-z]{2} [0-9]{1,2} at (?:1[012]|[1-9])(?::[0-5][0-9])?[ap]m) \(([^() ]+)\))?$"#
        guard text.utf8.count <= 65536, let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        var windows: [Self] = []
        var lines = text.split(whereSeparator: \.isNewline).map(String.init)
        // CLI 警告有時混入 stdout。只忽略已知警告，額度區內其他異常仍拒收。
        lines.removeAll { $0.hasPrefix("Permission deny rule (") && $0.contains("is not matched by file permission checks") }
        if let end = lines.firstIndex(of: "What's contributing to your usage?") {
            lines.removeSubrange(end...)
        }
        let official = lines.first == "You are currently using your subscription to power your Claude Code usage"
        if official { lines.removeFirst() }
        if lines.last == "Approximate · sessions on this machine only · shares overlap" { lines.removeLast() }
        for line in lines {
            guard let match = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else {
                let required = line.hasPrefix("Current session") || line.hasPrefix("Current week (all models)")
                guard !required, official || line.hasPrefix("Current ") else { return nil }
                logUnknown(line)
                continue
            }
            func field(_ index: Int) -> String? {
                Range(match.range(at: index), in: line).map { String(line[$0]) }
            }
            guard let name = field(1), !windows.contains(where: { $0.name == name }),
                  let value = field(2).flatMap(Int.init) else { return nil }
            let zone = field(5)
            var reset: Date?
            if let time = field(4) {
                guard let zone, let tz = TimeZone(identifier: zone) else { return nil }
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = tz
                let year = calendar.component(.year, from: now)
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.calendar = calendar
                formatter.timeZone = tz
                formatter.dateFormat = time.contains(":") ? "MMM d 'at' h:mma yyyy" : "MMM d 'at' ha yyyy"
                // 省略年份，最多跨過一個非閏年的世紀。
                for candidate in year...(year + 8) {
                    if let date = formatter.date(from: time + " \(candidate)"), date > now {
                        reset = date
                        break
                    }
                }
                // 剛過重置時 CLI 可能還回上一期日期，往後推會變成一年後。窗口最長 7 天，超出就整份不收。
                guard let found = reset, found.timeIntervalSince(now) <= 8 * 86400 else { return nil }
            }
            windows.append(Self(name: name, usedPercent: field(3) == "used" ? value : 100 - value,
                                resetAt: reset, sourceTimeZone: zone))
        }
        return windows.isEmpty ? nil : windows
    }
}

enum ClaudeUsageFailure: Equatable {
    enum Kind: String, Equatable {
        case environmentCheck = "環境檢查"
        case launchFailed = "啟動失敗"
        case timedOut = "逾時"
        case nonZeroExit = "非零結束"
        case outputTruncated = "輸出截斷"
        case parseFailed = "解析失敗"
    }

    case environmentCheck
    case launchFailed
    case timedOut(exitCode: Int32)
    case nonZeroExit(exitCode: Int32)
    case outputTruncated(exitCode: Int32)
    case parseFailed(exitCode: Int32)

    var kind: Kind {
        switch self {
        case .environmentCheck: return .environmentCheck
        case .launchFailed: return .launchFailed
        case .timedOut: return .timedOut
        case .nonZeroExit: return .nonZeroExit
        case .outputTruncated: return .outputTruncated
        case .parseFailed: return .parseFailed
        }
    }

    var exitCode: Int32? {
        switch self {
        case .environmentCheck, .launchFailed:
            return nil
        case .timedOut(let code), .nonZeroExit(let code), .outputTruncated(let code), .parseFailed(let code):
            return code
        }
    }

    /// 去識別化事件訊息：只含帳號 ID 前 4 碼、失敗種類與結束碼，不記 stdout／stderr／路徑／email／完整 ID。
    func eventLogMessage(accountID: UUID) -> String {
        let shortID = String(accountID.uuidString.prefix(4))
        let exitText = exitCode.map(String.init) ?? "無"
        return "額外 Claude 帳號查詢失敗（帳號=\(shortID) 失敗種類=\(kind.rawValue) 結束碼=\(exitText)）"
    }
}

struct ClaudeUsageSnapshot {
    let windows: [ClaudeUsageWindow]
    let readAt: Date?
    let error: String?
    let isLoading: Bool
    /// 供切帳、探測與自動重試判斷資料是否可信（更新失敗時仍為 true）。
    let isStale: Bool
    /// 供顯示層判斷上次成功資料本身是否已過舊（尚未讀過、滿 300 秒，或任一窗口跨過重置點）。
    let isDataExpired: Bool

    init(
        windows: [ClaudeUsageWindow],
        readAt: Date?,
        error: String?,
        isLoading: Bool,
        isStale: Bool,
        isDataExpired: Bool? = nil
    ) {
        self.windows = windows
        self.readAt = readAt
        self.error = error
        self.isLoading = isLoading
        self.isStale = isStale
        self.isDataExpired = isDataExpired ?? isStale
    }
}

/// 主執行緒持有狀態。每次登入換一個 Entry，過期回呼不能寫回同 ID 的新代次。
final class ClaudeAccountUsage: ObservableObject {
    static let shared = ClaudeAccountUsage()
    let objectWillChange = ObservableObjectPublisher()
    private enum QueryOutcome {
        case success([ClaudeUsageWindow])
        case failure(ClaudeUsageFailure)
    }
    private struct ExpirySignature: Equatable {
        let isDataExpired: Bool
        let passedResetWindowNames: Set<String>
    }
    private final class Entry {
        var windows: [ClaudeUsageWindow] = []
        var readAt: Date?
        var error: String?
        var loading = false
        var lastAttempt = Date.distantPast
        var retryAt = Date.distantPast
        var delay: TimeInterval = 300
        var lastLoggedFailureKind: ClaudeUsageFailure.Kind?
        var lastNotifiedExpiry = ExpirySignature(isDataExpired: true, passedResetWindowNames: [])
        var environment: (() -> ClaudeEnvironment?)?
        var reset: Date? { windows.compactMap(\.resetAt).min() }
    }
    // 即時限額事件優先於前一次成功的用量快照。
    private var limitedAt: [UUID: Date] = [:]
    func markLimited(_ id: UUID) { limitedAt[id] = now() }
    func waitingForFreshUsage(_ id: UUID) -> Bool {
        guard let hit = limitedAt[id] else { return false }
        return (snapshot(for: id).readAt ?? .distantPast) <= hit
    }
    private var entries: [String: Entry] = ["default": Entry()]
    private func key(_ id: UUID?) -> String { id?.uuidString ?? "default" }
    private let now: () -> Date
    private let queryTimeout: TimeInterval
    private let expirationInterval: TimeInterval
    private let allowedTestExecutable: String?
    private let logEvent: (String, String) -> Void
    private var expiryTimer: Timer?
    private var expiryTimerScheduledAt: Date = .distantPast
    var currentDate: Date { now() }
    init(
        now: @escaping () -> Date = Date.init,
        queryTimeout: TimeInterval = 15,
        expirationInterval: TimeInterval = 300,
        allowedTestExecutable: String? = nil,
        logEvent: @escaping (String, String) -> Void = { EventLog.log($0, $1) }
    ) {
        self.now = now
        self.queryTimeout = queryTimeout
        self.expirationInterval = expirationInterval
        self.allowedTestExecutable = allowedTestExecutable
        self.logEvent = logEvent
    }

    deinit {
        expiryTimer?.invalidate()
    }

    private func isAllowedExecutable(_ path: String) -> Bool {
        if !ClaudeEnvironment.testing { return true }
        if ClaudeEnvironment.flag("--chat-claude") == path { return true }
        if ClaudeTestRoots.unitRoot != nil, let allowedTestExecutable, allowedTestExecutable == path { return true }
        return false
    }

    private func expirySignature(for e: Entry, at date: Date) -> ExpirySignature {
        let passed = Set(e.windows.compactMap { window -> String? in
            guard let resetAt = window.resetAt, resetAt <= date else { return nil }
            return window.name
        })
        let expired = date.timeIntervalSince(e.readAt ?? .distantPast) >= expirationInterval || !passed.isEmpty
        return ExpirySignature(isDataExpired: expired, passedResetWindowNames: passed)
    }

    @discardableResult
    private func updateExpirySignature(for e: Entry, at date: Date) -> Bool {
        let current = expirySignature(for: e, at: date)
        guard e.lastNotifiedExpiry != current else { return false }
        e.lastNotifiedExpiry = current
        return true
    }

    private func syncAllExpirySignatures(at date: Date) -> Bool {
        var changed = false
        for entry in entries.values {
            if updateExpirySignature(for: entry, at: date) {
                changed = true
            }
        }
        return changed
    }

    private func nextExpiryTransitionDate(after date: Date) -> Date? {
        var earliest: Date?
        func consider(_ candidate: Date) {
            guard candidate > date else { return }
            if let current = earliest {
                if candidate < current { earliest = candidate }
            } else {
                earliest = candidate
            }
        }
        for entry in entries.values {
            if let readAt = entry.readAt {
                consider(readAt.addingTimeInterval(expirationInterval))
            }
            for window in entry.windows {
                if let resetAt = window.resetAt {
                    consider(resetAt)
                }
            }
        }
        return earliest
    }

    private func scheduleNextExpiryCheck(at date: Date) {
        let schedule = { [weak self] in
            guard let self else { return }
            self.expiryTimer?.invalidate()
            self.expiryTimer = nil
            guard let nextDate = self.nextExpiryTransitionDate(after: date) else { return }
            let interval = max(0.01, nextDate.timeIntervalSince(date))
            self.expiryTimerScheduledAt = date
            let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
                self?.handleExpiryTimerFired()
            }
            if interval >= 10 {
                timer.tolerance = 0.5
            }
            RunLoop.main.add(timer, forMode: .common)
            self.expiryTimer = timer
        }
        if Thread.isMainThread {
            schedule()
        } else {
            DispatchQueue.main.async(execute: schedule)
        }
    }

    private func handleExpiryTimerFired() {
        expiryTimer = nil
        let date = now()
        let changed = syncAllExpirySignatures(at: date)
        // 若時鐘未前進（例如單元測試固定假時鐘），不重複排程避免空轉。
        if date > expiryTimerScheduledAt {
            scheduleNextExpiryCheck(at: date)
        }
        if changed {
            objectWillChange.send()
        }
    }

    func snapshot(for id: UUID?, at date: Date? = nil) -> ClaudeUsageSnapshot {
        let e = entries[key(id)] ?? Entry()
        let date = date ?? now()
        let expired = date.timeIntervalSince(e.readAt ?? .distantPast) >= expirationInterval || (e.reset ?? .distantFuture) <= date
        let stale = e.error != nil || expired
        return ClaudeUsageSnapshot(windows: e.windows, readAt: e.readAt, error: e.error,
                                   isLoading: e.loading, isStale: stale, isDataExpired: expired)
    }

    func signedIn(_ id: UUID, environment: @escaping () -> ClaudeEnvironment?) {
        let e = entries[key(id)] ?? Entry()
        e.environment = environment
        entries[key(id)] = e
        refresh(id)
    }

    func invalidate(_ id: UUID?) {
        guard entries.removeValue(forKey: key(id)) != nil else { return }
        if id == nil { entries["default"] = Entry() }
        scheduleNextExpiryCheck(at: now())
        objectWillChange.send()
    }

    // 預設沿用 UsageMonitor 的排程與命令，只旁聽結果。
    func beginDefault() -> ([ClaudeUsageWindow]?) -> Void {
        let entry = entries["default"]!
        entry.loading = true
        updateExpirySignature(for: entry, at: now())
        objectWillChange.send()
        return { [weak self] result in
            guard let self, self.entries["default"] === entry else { return }
            self.finish(entry, result)
        }
    }

    // 只排 UUID 帳號，避免等待中的工作佔住預設查詢使用的全域工作執行緒。
    private static let queries: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 2
        return queue
    }()

    func refreshAll(manual: Bool = false) {
        let date = now()
        if let defaultEntry = entries["default"], updateExpirySignature(for: defaultEntry, at: date) {
            scheduleNextExpiryCheck(at: date)
            objectWillChange.send()
        }
        for id in entries.keys.compactMap(UUID.init(uuidString:)) { refresh(id, manual: manual) }
    }

    func refresh(_ id: UUID, manual: Bool = false) {
        guard let e = entries[key(id)] else { return }
        let date = now()
        let expiryChanged = updateExpirySignature(for: e, at: date)
        if expiryChanged {
            scheduleNextExpiryCheck(at: date)
        }
        guard !e.loading else {
            if expiryChanged { objectWillChange.send() }
            return
        }
        let reset = e.windows.compactMap(\.resetAt).contains { $0 <= date && $0 > e.lastAttempt }
        if manual {
            guard date.timeIntervalSince(e.lastAttempt) >= 30 else {
                if expiryChanged { objectWillChange.send() }
                return
            }
        } else {
            guard reset || (date >= e.retryAt && snapshot(for: id, at: date).isStale) else {
                if expiryChanged { objectWillChange.send() }
                return
            }
        }
        guard let environment = e.environment else {
            if expiryChanged { objectWillChange.send() }
            return
        }
        e.loading = true
        e.lastAttempt = date
        objectWillChange.send()
        Self.queries.addOperation { [self] in
            precondition(!Thread.isMainThread)
            guard DispatchQueue.main.sync(execute: { entries[key(id)] === e }) else { return }
            let outcome: QueryOutcome = {
                guard let env = environment(), env.executable.hasPrefix("/"),
                      isAllowedExecutable(env.executable) else {
                    return .failure(.environmentCheck)
                }
                let process = Process()
                process.executableURL = URL(fileURLWithPath: env.executable)
                process.currentDirectoryURL = URL(fileURLWithPath: env.root)
                process.arguments = ["-p", "/usage", "--no-session-persistence"]
                process.environment = env.variables
                guard let output = BoundedProcess.run(process, input: nil, timeout: queryTimeout,
                    drainGrace: 0.25, killGrace: 0.25, maxCapturedBytesPerStreamForTesting: 65536) else {
                    return .failure(.launchFailed)
                }
                if output.timedOut {
                    return .failure(.timedOut(exitCode: output.status))
                }
                if output.status != 0 {
                    return .failure(.nonZeroExit(exitCode: output.status))
                }
                if output.stdoutTruncated {
                    return .failure(.outputTruncated(exitCode: output.status))
                }
                guard let text = String(data: output.stdout, encoding: .utf8),
                      let windows = ClaudeUsageWindow.parse(text, now: now()) else {
                    return .failure(.parseFailed(exitCode: output.status))
                }
                return .success(windows)
            }()
            DispatchQueue.main.async { [self] in
                guard entries[key(id)] === e else { return }
                switch outcome {
                case .success(let windows):
                    finish(e, windows)
                    if let date = e.readAt {
                        UsageLog.record(windows.map {
                            UsageLog.Observation(pool: "Claude 帳號 · \(id.uuidString) · \($0.name)", kind: "percent",
                                                 remaining: 100 - $0.usedPercent, total: 100, resetAt: $0.resetAt)
                        }, at: date)
                    }
                case .failure(let failure):
                    finish(e, nil, accountID: id, failure: failure)
                }
            }
        }
    }

    private func finish(_ e: Entry, _ result: [ClaudeUsageWindow]?, accountID: UUID? = nil, failure: ClaudeUsageFailure? = nil) {
        let date = now()
        e.loading = false
        if let result {
            e.windows = result
            e.readAt = date
            e.error = nil
            e.delay = 300
            e.retryAt = .distantPast
            e.lastLoggedFailureKind = nil
        } else {
            e.error = "無法取得"
            e.retryAt = date.addingTimeInterval(e.delay)
            e.delay = min(1800, e.delay * 2)
            if let accountID, let failure, e.lastLoggedFailureKind != failure.kind {
                e.lastLoggedFailureKind = failure.kind
                logEvent("用量", failure.eventLogMessage(accountID: accountID))
            }
        }
        updateExpirySignature(for: e, at: date)
        scheduleNextExpiryCheck(at: date)
        objectWillChange.send()
    }
}
