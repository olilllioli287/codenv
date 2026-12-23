import AppKit
import Combine
import Darwin
import Foundation

/// 撞 5 小時額度上限後可自動接續的聊天室角色（規格 §4 項 1：僅總指揮與區長）
enum QuotaWakeRole: String, Codable, Equatable {
    case commander
    case areaLead

    var label: String {
        switch self {
        case .commander: return "總指揮"
        case .areaLead: return "區長"
        }
    }
}

/// 解析限額重置訊息的純邏輯結果
enum QuotaLimitParseResult: Equatable {
    case scheduled(resetAt: Date, wakeAt: Date, timeZoneIdentifier: String)
    case weeklyOrDateLimit(rawReset: String)
    case unparseable(rawText: String)
}

/// 偵測與解析 Claude 限額事件（純函式，時間與時區可注入）
enum QuotaLimitParser {
    static let wakeOffsetSeconds: TimeInterval = 90
    /// 解析重置時刻時對「過去時刻」的容忍窗口（10 分鐘），明顯大於接續延遲（90 秒），避免同窗再撞被推到隔天。
    static let pastResetToleranceSeconds: TimeInterval = 10 * 60

    /// 偵測 Claude 的合成限額事件：
    /// `type == "assistant"`、`isApiErrorMessage == true`、`error == "rate_limit"`、
    /// `apiErrorStatus == 429`、`message.model == "<synthetic>"`
    static func isRateLimitEvent(_ event: [String: Any]) -> Bool {
        guard event["type"] as? String == "assistant",
              event["isApiErrorMessage"] as? Bool == true,
              event["error"] as? String == "rate_limit",
              let message = event["message"] as? [String: Any] else {
            return false
        }
        let model = (message["model"] as? String) ?? (event["model"] as? String)
        guard model == "<synthetic>" else { return false }

        let rawStatus = event["apiErrorStatus"] ?? message["apiErrorStatus"]
        guard let statusNumber = rawStatus as? NSNumber,
              CFGetTypeID(statusNumber) != CFBooleanGetTypeID(),
              statusNumber.intValue == 429 else {
            return false
        }
        return true
    }

    static func extractAssistantText(from event: [String: Any]) -> String {
        guard let message = event["message"] as? [String: Any],
              let content = message["content"] else {
            return ""
        }
        if let s = content as? String {
            return s
        }
        if let blocks = content as? [[String: Any]] {
            return blocks.compactMap { block in
                guard block["type"] as? String == "text" else { return nil }
                return block["text"] as? String
            }.joined(separator: "\n")
        }
        return ""
    }

    static func resolveTimeZone(_ raw: String) -> TimeZone? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let tz = TimeZone(identifier: trimmed) { return tz }
        if let tz = TimeZone(abbreviation: trimmed) { return tz }

        let ns = trimmed as NSString
        let range = NSRange(location: 0, length: ns.length)
        if let match = utcOffsetRegex.firstMatch(in: trimmed, options: [], range: range) {
            let sign = ns.substring(with: match.range(at: 1)) == "-" ? -1 : 1
            guard let hours = Int(ns.substring(with: match.range(at: 2))), (0...14).contains(hours) else {
                return nil
            }
            let minRange = match.range(at: 3)
            let minutes = minRange.location != NSNotFound ? (Int(ns.substring(with: minRange)) ?? -1) : 0
            guard (0...59).contains(minutes) else { return nil }
            let totalSeconds = sign * (hours * 3600 + minutes * 60)
            return TimeZone(secondsFromGMT: totalSeconds)
        }
        return nil
    }

    static func mentionsWeeklyLimit(_ text: String) -> Bool {
        containsMatch(weeklyKeywordRegex, in: text) || text.contains("每週")
    }

    static func isAccountFiveHourLimit(_ event: [String: Any]) -> Bool {
        guard event["parent_tool_use_id"] == nil || event["parent_tool_use_id"] is NSNull,
              event["isSidechain"] as? Bool != true, isRateLimitEvent(event) else { return false }
        let text = extractAssistantText(from: event).lowercased()
        let scope = text.replacingOccurrences(of: "all models", with: "")
            .replacingOccurrences(of: "所有模型", with: "").replacingOccurrences(of: "全模型", with: "")
        return !mentionsWeeklyLimit(text)
            && !["opus", "sonnet", "haiku", "fable", "model", "模型"].contains(where: scope.contains)
            && ["5-hour", "5 hour", "5h limit", "5 小時", "5小時", "session limit"].contains(where: text.contains)
    }

    static func isAccountWeeklyLimit(_ event: [String: Any]) -> Bool {
        guard event["parent_tool_use_id"] == nil || event["parent_tool_use_id"] is NSNull,
              event["isSidechain"] as? Bool != true, isRateLimitEvent(event) else { return false }
        let text = extractAssistantText(from: event).lowercased()
        guard mentionsWeeklyLimit(text),
              !["opus", "sonnet", "haiku", "fable", "單一模型", "特定模型"].contains(where: text.contains) else { return false }
        let scope = text.replacingOccurrences(of: "all models", with: "")
            .replacingOccurrences(of: "所有模型", with: "").replacingOccurrences(of: "全模型", with: "")
        return !scope.contains("model") && !scope.contains("模型")
    }

    static func parse(
        text: String,
        now: Date = Date(),
        defaultTimeZone: TimeZone = .current
    ) -> QuotaLimitParseResult {
        let trimmedFull = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedFull.isEmpty else {
            return .unparseable(rawText: text)
        }

        if mentionsWeeklyLimit(trimmedFull) {
            return .weeklyOrDateLimit(rawReset: trimmedFull)
        }

        let nsFull = trimmedFull as NSString
        guard let resetsMatch = resetsKeywordRegex.firstMatch(
            in: trimmedFull,
            options: [],
            range: NSRange(location: 0, length: nsFull.length)
        ) else {
            return .unparseable(rawText: text)
        }

        let afterResetsStart = resetsMatch.range.location + resetsMatch.range.length
        let rawTail = nsFull.substring(from: afterResetsStart)
        let tailLine = rawTail.split(whereSeparator: \.isNewline).first.map(String.init) ?? rawTail
        let tail = tailLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tail.isEmpty else {
            return .unparseable(rawText: text)
        }

        let nsTail = tail as NSString
        guard let timeMatch = clockTimeRegex.firstMatch(
            in: tail,
            options: [],
            range: NSRange(location: 0, length: nsTail.length)
        ) else {
            if containsDateIndicator(tail) {
                return .weeklyOrDateLimit(rawReset: tail)
            }
            return .unparseable(rawText: text)
        }

        guard let rawHour = Int(nsTail.substring(with: timeMatch.range(at: 1))), (1...12).contains(rawHour) else {
            return .unparseable(rawText: text)
        }
        let minRange = timeMatch.range(at: 2)
        let minute = minRange.location != NSNotFound ? (Int(nsTail.substring(with: minRange)) ?? -1) : 0
        guard (0...59).contains(minute) else {
            return .unparseable(rawText: text)
        }
        let meridiem = nsTail.substring(with: timeMatch.range(at: 3)).lowercased()
        let hour24: Int
        if meridiem == "am" {
            hour24 = rawHour == 12 ? 0 : rawHour
        } else {
            hour24 = rawHour == 12 ? 12 : rawHour + 12
        }

        let afterTime = nsTail.substring(from: timeMatch.range.length)
            .trimmingCharacters(in: .whitespaces)
        var tzRaw: String? = nil
        var afterTZ = afterTime

        if afterTime.hasPrefix("("),
           let closeIdx = afterTime.firstIndex(of: ")") {
            let inner = String(afterTime[afterTime.index(after: afterTime.startIndex)..<closeIdx])
            tzRaw = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            afterTZ = String(afterTime[afterTime.index(after: closeIdx)...])
                .trimmingCharacters(in: .whitespaces)
        }

        if !afterTZ.isEmpty {
            if containsDateIndicator(afterTZ) {
                return .weeklyOrDateLimit(rawReset: tail)
            }
            if let firstChar = afterTZ.first, !allowedTrailingPunctuation.contains(firstChar) {
                return .unparseable(rawText: text)
            }
        }

        let timeZone: TimeZone
        if let tzRaw {
            guard let resolved = resolveTimeZone(tzRaw) else {
                return .unparseable(rawText: text)
            }
            timeZone = resolved
        } else {
            timeZone = defaultTimeZone
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        let startOfToday = calendar.startOfDay(for: now)
        let cutoff = now.addingTimeInterval(-pastResetToleranceSeconds)
        var resolvedResetAt: Date?

        // 依序檢查昨天、今天、明天（以 startOfDay 加減天數避免 DST 偏差）：
        // 若重置時刻早於現在不超過 pastResetToleranceSeconds（含同窗再撞與剛過午夜的情況），視為本次重置；否則推向下一天。
        for dayOffset in [-1, 0, 1] {
            guard let targetDay = calendar.date(byAdding: .day, value: dayOffset, to: startOfToday) else {
                continue
            }
            let dayComps = calendar.dateComponents([.year, .month, .day], from: targetDay)
            var candidateComps = DateComponents()
            candidateComps.calendar = calendar
            candidateComps.timeZone = timeZone
            candidateComps.year = dayComps.year
            candidateComps.month = dayComps.month
            candidateComps.day = dayComps.day
            candidateComps.hour = hour24
            candidateComps.minute = minute
            candidateComps.second = 0
            guard let candidate = calendar.date(from: candidateComps) else { continue }
            if candidate >= cutoff {
                resolvedResetAt = candidate
                break
            }
        }

        guard let resetAt = resolvedResetAt else {
            return .unparseable(rawText: text)
        }

        let wakeAt = max(now, resetAt.addingTimeInterval(wakeOffsetSeconds))
        return .scheduled(resetAt: resetAt, wakeAt: wakeAt, timeZoneIdentifier: timeZone.identifier)
    }

    private static let allowedTrailingPunctuation: Set<Character> = [".", "。", "!", "！", "·", "•", ";", ","]
    private static let weeklyKeywordRegex = try! NSRegularExpression(pattern: #"(?i)\bweekly\b"#)
    private static let resetsKeywordRegex = try! NSRegularExpression(pattern: #"(?i)\bresets\b\s*"#)
    private static let clockTimeRegex = try! NSRegularExpression(pattern: #"(?i)^(\d{1,2})(?::(\d{2}))?\s*(am|pm)\b"#)
    private static let utcOffsetRegex = try! NSRegularExpression(pattern: #"(?i)^(?:UTC|GMT)\s*([+-])\s*(\d{1,2})(?::?(\d{2}))?$"#)
    private static let dateIndicatorRegexes: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: #"(?i)\b(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\b"#),
        try! NSRegularExpression(pattern: #"(?i)\b(?:mon(?:day)?|tue(?:s(?:day)?)?|wed(?:nesday)?|thu(?:r(?:s(?:day)?)?)?|fri(?:day)?|sat(?:urday)?|sun(?:day)?)\b"#),
        try! NSRegularExpression(pattern: #"\b\d{4}-\d{1,2}-\d{1,2}\b"#),
        try! NSRegularExpression(pattern: #"\b\d{1,2}/\d{1,2}\b"#),
        try! NSRegularExpression(pattern: #"\d{1,2}月\d{1,2}[日號]?"#),
        try! NSRegularExpression(pattern: #"(?i)\b(?:tomorrow|next\s+week)\b"#),
    ]

    private static func containsMatch(_ regex: NSRegularExpression, in text: String) -> Bool {
        let ns = text as NSString
        return regex.firstMatch(in: text, options: [], range: NSRange(location: 0, length: ns.length)) != nil
    }

    private static func containsDateIndicator(_ text: String) -> Bool {
        dateIndicatorRegexes.contains { containsMatch($0, in: text) }
    }
}

/// 需持久化於 quota-wakes.json 的未排程限額類型（僅每週／帶日期上限與重置時間無法解析）
enum QuotaWakeUnscheduledLimitKind: String, Codable, Equatable {
    case weeklyOrDateLimit
    case unparseable
}

/// 單格額度重置接續持久化紀錄
struct QuotaWakeRecord: Codable, Equatable, Identifiable {
    var id: UUID { conversationID }
    var conversationID: UUID
    var role: QuotaWakeRole
    var resetAt: Date?
    var wakeAt: Date?
    var attempts: Int = 0
    var lastAttemptAt: Date? = nil
    var lastHitAt: Date
    var expiredNotifiedAt: Date? = nil
    var exhaustedNotifiedAt: Date? = nil
    var unscheduledLimitKind: QuotaWakeUnscheduledLimitKind? = nil
    /// 是否因達 2 次上限或排程逾期超過 6 小時而停在未排程狀態（選填欄位以相容舊版 App；`true`＝未排程停止、`false`＝已明確清除、`nil`＝未標記或舊存檔由既有欄位推導）。
    var unscheduledStopped: Bool? = nil
    /// 撞限當時 5 小時窗已用的百分比（沒有可信讀數就是 nil），用來判斷之後有沒有提早歸零。
    var used: Int? = nil
    /// 因官方額外重置提早接續的時間；每筆只提早一次，使用者親自送訊息移除紀錄後才重新算。
    var earlyWakeAt: Date? = nil
}

/// 主檔寫入失敗時的旁路作廢紀錄，防止取消後立即重開 App 讓舊排程復活
struct QuotaWakeCancellation: Codable, Equatable {
    var conversationID: UUID
    var cancelledAt: Date
    var reason: String
    var resetAttempts: Bool
    var unscheduledLimitKind: QuotaWakeUnscheduledLimitKind? = nil
    var unscheduledStopped: Bool? = nil
}

/// 送出前的狀態檢查結果
enum QuotaWakePreflight: Equatable {
    case ready
    /// 目標已封存或不存在（刪除）：移除整筆紀錄並歸零次數
    case drop(reason: String)
    /// 目標仍在但暫不符送出資格（不再是總指揮／區長、非 Claude、非聊天介面等）：僅取消本次排程時間，保留 attempts
    case cancelKeepAttempts(reason: String)
    case deferRetry(reason: String)
}

/// 收到限額事件後的處理結果
enum QuotaWakeHitOutcome: Equatable {
    case ignoredNotRateLimit
    case ignoredIneligible
    case ignoredProtected
    case ignoredSuspended
    case saveFailed
    case scheduled(wakeAt: Date, attempts: Int)
    case weeklyLimitNotified
    case unparseableNotified
    case exhausted
}

/// `<state>/quota-wakes.json` 持久化儲存與到點接續排程控制器
final class QuotaWakeStore: ObservableObject {
    static let defaultFileName = "quota-wakes.json"
    static let maxAttempts = 2
    static let retryDelaySeconds: TimeInterval = 10 * 60
    static let maxOverdueSeconds: TimeInterval = 6 * 3600
    static let staggerSeconds: TimeInterval = 30
    static let continueMessage = "額度已重置。先核對現況再接著做；不可逆或對外的操作先問使用者。"

    private struct FilePayload: Codable {
        var version: Int
        var records: [QuotaWakeRecord]
    }

    private struct CancellationFilePayload: Codable {
        var version: Int
        var cancellations: [QuotaWakeCancellation]
    }

    let fileURL: URL
    var cancelledFileURL: URL { Self.cancelledFileURL(for: fileURL) }

    static func cancelledFileURL(for fileURL: URL) -> URL {
        let dir = fileURL.deletingLastPathComponent()
        let base = fileURL.deletingPathExtension().lastPathComponent
        return dir.appendingPathComponent("\(base).cancelled.json")
    }

    @Published private(set) var records: [QuotaWakeRecord] = []
    private(set) var protectOriginal = false
    private(set) var unsaved = false
    var suspended = false

    var nowProvider: () -> Date
    var defaultTimeZoneProvider: () -> TimeZone
    // 找不到對話時沿用原流程，等到期後由 preflight 決定是否清除。
    var accountID: (UUID) -> UUID? = { _ in nil }
    var roleOf: (UUID) -> QuotaWakeRole? = { _ in nil }
    /// 5 小時窗目前可信的已用百分比；沒有就 nil。
    var fiveHourUsed: (Date) -> Int? = { _ in nil }
    /// 撞限之後的新讀數是否證明額度已提早歸零（官方額外重置，原訂重置時間不變）。
    var wasZeroed: (QuotaWakeRecord, Date) -> Bool = { _, _ in false }
    var preflight: (UUID) -> QuotaWakePreflight = { _ in .deferRetry(reason: "尚未接線") }
    var deliver: (_ conversationID: UUID, _ message: String) -> Bool = { _, _ in false }
    var notifyPane: (_ conversationID: UUID, _ message: String, _ markUnread: Bool) -> Void = { _, _, _ in }
    var writeOverride: ((Data, URL) -> Bool)?
    var startupTickDelay: TimeInterval = 5
    var wakeTickDelay: TimeInterval = 5
    var wakeNotificationCenterOverride: NotificationCenter?

    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var startupTickWorkItem: DispatchWorkItem?
    private var wakeTickWorkItem: DispatchWorkItem?
    private var runGeneration: UInt64 = 0
    private var lastGlobalSendAt: Date?
    private var unparseableNotifiedKeys: Set<String> = []
    private var deferredLogReasons: [UUID: String] = [:]
    private var pendingPaneNotices: [UUID: [String]] = [:]
    private var unscheduledRateLimitIDs: Set<UUID> = []
    private var pendingCancellations: [QuotaWakeCancellation] = []

    init(
        fileURL: URL,
        nowProvider: @escaping () -> Date = { ScheduleStore.now() },
        defaultTimeZoneProvider: @escaping () -> TimeZone = { .current }
    ) {
        self.fileURL = fileURL
        self.nowProvider = nowProvider
        self.defaultTimeZoneProvider = defaultTimeZoneProvider

        var st = stat()
        if lstat(fileURL.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFREG,
                  let data = try? Data(contentsOf: fileURL),
                  !data.isEmpty,
                  let payload = try? Self.makeDecoder().decode(FilePayload.self, from: data),
                  payload.version == 1 else {
                protectOriginal = true
                EventLog.log("額度續做", "quota-wakes.json 損壞或無法讀取，已保留原檔且停用自動接續")
                return
            }
            records = payload.records
            // 重開後仍要跟上一次送出錯開；存檔時間在未來（改過時鐘）就不採計，免得一直不送
            lastGlobalSendAt = records.compactMap(\.lastAttemptAt).filter { $0 <= nowProvider() }.max()
        } else {
            let err = errno
            if err != ENOENT {
                protectOriginal = true
                EventLog.log("額度續做", "檢查 quota-wakes.json 失敗（errno=\(err)），已保留原檔且停用自動接續")
                return
            }
        }

        var cancelSt = stat()
        if lstat(cancelledFileURL.path, &cancelSt) == 0 {
            guard (cancelSt.st_mode & S_IFMT) == S_IFREG,
                  let data = try? Data(contentsOf: cancelledFileURL),
                  !data.isEmpty,
                  let payload = try? Self.makeDecoder().decode(CancellationFilePayload.self, from: data),
                  payload.version == 1 else {
                protectOriginal = true
                records = []
                EventLog.log("額度續做", "\(cancelledFileURL.lastPathComponent) 損壞或無法讀取，為避免已取消排程復活已停用自動接續")
                return
            }
            pendingCancellations = payload.cancellations
            applyPendingCancellationsToRecords()
            unsaved = true
        } else {
            let err = errno
            if err != ENOENT {
                protectOriginal = true
                records = []
                EventLog.log("額度續做", "檢查 \(cancelledFileURL.lastPathComponent) 失敗（errno=\(err)），為避免已取消排程復活已停用自動接續")
                return
            }
        }
    }

    deinit {
        stop()
    }

    func start() {
        guard timer == nil else { return }
        if !suspended { records.removeAll { accountID($0.conversationID) != nil } }
        runGeneration &+= 1
        let generation = runGeneration
        let startupItem = DispatchWorkItem { [weak self] in
            guard let self, self.runGeneration == generation else { return }
            self.startupTickWorkItem = nil
            self.tick()
        }
        startupTickWorkItem = startupItem
        DispatchQueue.main.asyncAfter(deadline: .now() + startupTickDelay, execute: startupItem)
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.tick()
        }
        wakeObserver = (wakeNotificationCenterOverride ?? NSWorkspace.shared.notificationCenter).addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.runGeneration == generation else { return }
            self.wakeTickWorkItem?.cancel()
            let wakeItem = DispatchWorkItem { [weak self] in
                guard let self, self.runGeneration == generation else { return }
                self.wakeTickWorkItem = nil
                self.tick()
            }
            self.wakeTickWorkItem = wakeItem
            DispatchQueue.main.asyncAfter(deadline: .now() + self.wakeTickDelay, execute: wakeItem)
        }
    }

    func stop() {
        runGeneration &+= 1
        startupTickWorkItem?.cancel()
        startupTickWorkItem = nil
        wakeTickWorkItem?.cancel()
        wakeTickWorkItem = nil
        timer?.invalidate()
        timer = nil
        if let wakeObserver {
            (wakeNotificationCenterOverride ?? NSWorkspace.shared.notificationCenter).removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    func record(for id: UUID) -> QuotaWakeRecord? {
        records.first { $0.conversationID == id }
    }

    /// 該聊天室目前是否正處於「撞上限等待額度重置自動續做」期間（未停用、未用完上限且有未超過 6 小時補送視窗的 wakeAt 排程）。
    func isWaitingForQuotaReset(_ id: UUID, now explicitNow: Date? = nil) -> Bool {
        guard !protectOriginal, !suspended, !unscheduledRateLimitIDs.contains(id) else { return false }
        guard let rec = record(for: id),
              rec.unscheduledLimitKind == nil,
              rec.unscheduledStopped != true,
              rec.attempts < Self.maxAttempts,
              let wakeAt = rec.wakeAt else { return false }
        let now = explicitNow ?? nowProvider()
        return now.timeIntervalSince(wakeAt) <= Self.maxOverdueSeconds
    }

    /// 判斷紀錄是否處於「因達上限或逾期超過 6 小時而停在未排程」狀態。
    /// 新存檔直接看 `unscheduledStopped`（`true`／`false`）；舊存檔缺少此欄位（`nil`）時由既有的達上限／逾期通知時間戳推導。
    private func isPersistedUnscheduledStopped(_ rec: QuotaWakeRecord) -> Bool {
        if let stopped = rec.unscheduledStopped {
            return stopped
        }
        return rec.exhaustedNotifiedAt != nil || rec.expiredNotifiedAt != nil
    }

    /// 清除持久化的「達上限／逾期停在未排程」標記而不更動通知去重時間戳。
    /// 若仍帶有 `exhaustedNotifiedAt`／`expiredNotifiedAt`，明確寫入 `false` 以覆蓋舊存檔推導；否則寫 `nil` 省略鍵值。
    private func clearPersistedUnscheduledStopped(at idx: Int) {
        if records[idx].exhaustedNotifiedAt != nil || records[idx].expiredNotifiedAt != nil {
            records[idx].unscheduledStopped = false
        } else {
            records[idx].unscheduledStopped = nil
        }
    }

    /// 該聊天室最後是否撞限額且目前沒有有效的自動續做排程（含停用狀態、一般 Claude 聊天室、週上限／日期上限、無法解析、續做用完 2 次、或排程已逾期超過 6 小時）。
    func hasUnscheduledRateLimit(_ id: UUID, now explicitNow: Date? = nil) -> Bool {
        if isWaitingForQuotaReset(id, now: explicitNow) {
            return false
        }
        if unscheduledRateLimitIDs.contains(id) {
            return true
        }
        guard let rec = record(for: id) else { return false }
        if rec.unscheduledLimitKind != nil || isPersistedUnscheduledStopped(rec) {
            return true
        }
        let now = explicitNow ?? nowProvider()
        if let wakeAt = rec.wakeAt,
           suspended || rec.attempts >= Self.maxAttempts || now.timeIntervalSince(wakeAt) > Self.maxOverdueSeconds {
            return true
        }
        return false
    }

    /// 目標完成正常回合後，清除未排程限額標記（含持久化的每週／帶日期上限、無法解析與達上限／逾期未排程狀態；不影響已存的 attempts 次數與通知去重時間戳）。
    func clearUnscheduledRateLimit(for id: UUID) {
        unscheduledRateLimitIDs.remove(id)
        guard let idx = records.firstIndex(where: { $0.conversationID == id }),
              records[idx].unscheduledLimitKind != nil || isPersistedUnscheduledStopped(records[idx]) else {
            return
        }
        records[idx].unscheduledLimitKind = nil
        clearPersistedUnscheduledStopped(at: idx)
        if save() {
            EventLog.log("額度續做", "\(Self.shortTag(id))：完成正常回合，已清除未排程限額狀態")
        } else {
            handleCancelSaveFailure(for: id, reason: "完成正常回合", resetAttempts: false, unscheduledStopped: false)
        }
    }

    func enqueuePendingPaneNotice(for id: UUID, message: String) {
        var queue = pendingPaneNotices[id] ?? []
        queue.append(message)
        if queue.count > 3 {
            queue = Array(queue.suffix(3))
        }
        pendingPaneNotices[id] = queue
    }

    func flushPendingPaneNotices(for id: UUID) -> [String] {
        pendingPaneNotices.removeValue(forKey: id) ?? []
    }

    @discardableResult
    func handleRateLimitEvent(_ event: [String: Any], for id: UUID, now explicitNow: Date? = nil) -> QuotaWakeHitOutcome {
        guard accountID(id) == nil else { return .ignoredIneligible }
        guard QuotaLimitParser.isRateLimitEvent(event) else {
            return .ignoredNotRateLimit
        }
        if protectOriginal || suspended {
            unscheduledRateLimitIDs.insert(id)
            let reasons: [String] = [
                protectOriginal ? "quota-wakes.json 損壞或無法讀取" : nil,
                suspended ? "state.json 讀取失敗" : nil,
            ].compactMap { $0 }
            let reasonText = reasons.joined(separator: "、")
            EventLog.log("額度續做", "\(Self.shortTag(id))：自動接續目前停用（\(reasonText)），未排程")
            notifyPane(id, "自動接續目前停用（\(reasonText)），請自行接續。", true)
            return protectOriginal ? .ignoredProtected : .ignoredSuspended
        }
        guard let role = roleOf(id) else {
            unscheduledRateLimitIDs.insert(id)
            return .ignoredIneligible
        }

        let now = explicitNow ?? nowProvider()
        let tz = defaultTimeZoneProvider()
        let text = QuotaLimitParser.extractAssistantText(from: event)
        let tag = Self.shortTag(id)

        switch QuotaLimitParser.parse(text: text, now: now, defaultTimeZone: tz) {
        case .weeklyOrDateLimit:
            unscheduledRateLimitIDs.insert(id)
            persistUnscheduledLimit(for: id, role: role, kind: .weeklyOrDateLimit, reason: "每週或帶日期上限", at: now)
            EventLog.log("額度續做", "\(tag)（\(role.label)）收到每週或帶日期上限，不自動排程接續")
            notifyPane(id, "已達每週／指定日期額度上限（不自動排程接續）。", true)
            return .weeklyLimitNotified

        case .unparseable:
            unscheduledRateLimitIDs.insert(id)
            persistUnscheduledLimit(for: id, role: role, kind: .unparseable, reason: "重置時間無法解析", at: now)
            let dedupKey = "\(id.uuidString.lowercased())|\(text)"
            EventLog.log("額度續做", "\(tag)（\(role.label)）限額重置時間無法解析，不自動排程")
            if unparseableNotifiedKeys.insert(dedupKey).inserted {
                notifyPane(id, "收到額度上限通知，但重置時間格式無法解析，未排程自動接續。", true)
            }
            return .unparseableNotified

        case .scheduled(let resetAt, let parsedWakeAt, let tzID):
            let idx = records.firstIndex(where: { $0.conversationID == id })
            let existingAttempts = idx.map { records[$0].attempts } ?? 0

            if existingAttempts >= Self.maxAttempts {
                unscheduledRateLimitIDs.insert(id)
                let firstExhaustedNotice: Bool
                if let idx {
                    let hadScheduledWake = records[idx].wakeAt != nil || records[idx].resetAt != nil
                    firstExhaustedNotice = records[idx].exhaustedNotifiedAt == nil
                    records[idx].resetAt = nil
                    records[idx].wakeAt = nil
                    records[idx].lastHitAt = now
                    records[idx].unscheduledLimitKind = nil
                    records[idx].unscheduledStopped = true
                    if firstExhaustedNotice {
                        records[idx].exhaustedNotifiedAt = now
                    }
                    if !save() {
                        handleCancelSaveFailure(
                            for: id,
                            reason: "已達自動接續上限",
                            resetAttempts: false,
                            unscheduledStopped: true,
                            notifyOnFailure: hadScheduledWake,
                            at: now
                        )
                    }
                } else {
                    firstExhaustedNotice = true
                }
                EventLog.log("額度續做", "\(tag)（\(role.label)）已達自動接續上限（\(Self.maxAttempts) 次），不再自動送出")
                if firstExhaustedNotice {
                    notifyPane(id, "已達 5 小時額度自動接續上限（\(Self.maxAttempts) 次），不再自動送出；請親自送出下一則訊息。", true)
                }
                return .exhausted
            }

            let effectiveWakeAt = existingAttempts > 0
                ? max(parsedWakeAt, now.addingTimeInterval(Self.retryDelaySeconds))
                : parsedWakeAt

            let previousRecords = records
            let hadUnsavedBefore = unsaved

            if let idx {
                records[idx].role = role
                records[idx].resetAt = resetAt
                records[idx].wakeAt = effectiveWakeAt
                records[idx].lastHitAt = now
                records[idx].used = fiveHourUsed(now)
                records[idx].expiredNotifiedAt = nil
                records[idx].unscheduledLimitKind = nil
                clearPersistedUnscheduledStopped(at: idx)
            } else {
                records.append(QuotaWakeRecord(
                    conversationID: id,
                    role: role,
                    resetAt: resetAt,
                    wakeAt: effectiveWakeAt,
                    attempts: 0,
                    lastAttemptAt: nil,
                    lastHitAt: now,
                    expiredNotifiedAt: nil,
                    exhaustedNotifiedAt: nil,
                    unscheduledLimitKind: nil,
                    unscheduledStopped: nil,
                    used: fiveHourUsed(now)
                ))
            }

            let resetText = Self.formatTime(resetAt)
            guard save() else {
                records = previousRecords
                if let idx, records[idx].wakeAt != nil || records[idx].resetAt != nil {
                    records[idx].wakeAt = nil
                    records[idx].resetAt = nil
                    unsaved = true
                    handleCancelSaveFailure(
                        for: id,
                        reason: "更新排程寫檔失敗",
                        resetAttempts: false,
                        unscheduledStopped: false,
                        notifyOnFailure: false,
                        at: now
                    )
                } else {
                    unsaved = hadUnsavedBefore
                }
                unscheduledRateLimitIDs.insert(id)
                EventLog.log("額度續做", "\(tag)（\(role.label)）偵測 5 小時上限（重置 \(resetText) \(tzID)），寫入 quota-wakes.json 失敗，未排程自動接續")
                notifyPane(id, "已達 5 小時額度上限，但寫入自動接續排程失敗，未排程自動接續，請自行接續。", true)
                return .saveFailed
            }

            deferredLogReasons.removeValue(forKey: id)
            unscheduledRateLimitIDs.remove(id)
            let whenText = Self.formatTime(effectiveWakeAt)
            EventLog.log("額度續做", "\(tag)（\(role.label)）偵測 5 小時上限（重置 \(resetText) \(tzID)），已排程於 \(whenText) 自動接續（已用 \(existingAttempts)/\(Self.maxAttempts) 次）")
            notifyPane(id, "已達 5 小時額度上限，將於 \(whenText) 自動接續（剩餘 \(Self.maxAttempts - existingAttempts)/\(Self.maxAttempts) 次）。", false)
            return .scheduled(wakeAt: effectiveWakeAt, attempts: existingAttempts)
        }
    }

    /// 只有使用者本人在該格送訊（或封存、刪除、交接）才移除整筆紀錄並歸零次數。
    /// 若主檔寫入失敗，會將 `unsaved` 留給後續 `tick()` 重試同步並寫入旁路作廢檔 `quota-wakes.cancelled.json`，避免重開復活。
    /// 限制：若整個狀態目錄同時不可寫入導致旁路作廢檔也失敗，本次絕不會送出且會在該格提示，但若在恢復可寫前立即重開 App，舊排程仍可能從未更新的主檔載入。
    func cancelAndReset(for id: UUID, reason: String) {
        deferredLogReasons.removeValue(forKey: id)
        unscheduledRateLimitIDs.remove(id)
        let prefix = "\(id.uuidString.lowercased())|"
        unparseableNotifiedKeys = unparseableNotifiedKeys.filter { !$0.hasPrefix(prefix) }
        guard records.contains(where: { $0.conversationID == id }) else { return }
        records.removeAll { $0.conversationID == id }
        if save() {
            EventLog.log("額度續做", "\(Self.shortTag(id))：因「\(reason)」移除自動接續紀錄並歸零次數")
        } else {
            handleCancelSaveFailure(for: id, reason: reason, resetAttempts: true)
        }
    }

    private func persistUnscheduledLimit(
        for id: UUID,
        role: QuotaWakeRole,
        kind: QuotaWakeUnscheduledLimitKind,
        reason: String,
        at now: Date
    ) {
        let hadScheduledWake: Bool
        let attempts: Int
        if let idx = records.firstIndex(where: { $0.conversationID == id }) {
            hadScheduledWake = records[idx].wakeAt != nil || records[idx].resetAt != nil
            attempts = records[idx].attempts
            records[idx].role = role
            records[idx].wakeAt = nil
            records[idx].resetAt = nil
            records[idx].lastHitAt = now
            records[idx].unscheduledLimitKind = kind
            clearPersistedUnscheduledStopped(at: idx)
        } else {
            hadScheduledWake = false
            attempts = 0
            records.append(QuotaWakeRecord(
                conversationID: id,
                role: role,
                resetAt: nil,
                wakeAt: nil,
                attempts: 0,
                lastAttemptAt: nil,
                lastHitAt: now,
                expiredNotifiedAt: nil,
                exhaustedNotifiedAt: nil,
                unscheduledLimitKind: kind,
                unscheduledStopped: nil
            ))
        }

        if save() {
            if hadScheduledWake {
                EventLog.log("額度續做", "\(Self.shortTag(id))：因「\(reason)」清除既有排程時間（保留已用次數 \(attempts)/\(Self.maxAttempts)）")
            }
        } else if hadScheduledWake {
            handleCancelSaveFailure(for: id, reason: reason, resetAttempts: false, unscheduledLimitKind: kind, unscheduledStopped: false, at: now)
        } else {
            EventLog.log("額度續做", "\(Self.shortTag(id))：因「\(reason)」寫入未排程限額狀態失敗，將於後續重試同步")
        }
    }

    /// 收到別格訊息、`codenv-todo send`、監看或通知時，只取消這次排程時間或已持久化的未排程限額狀態，保留已用次數與通知去重時間戳。
    func cancelScheduledWakeKeepingAttempts(for id: UUID, reason: String) {
        deferredLogReasons.removeValue(forKey: id)
        unscheduledRateLimitIDs.remove(id)
        guard let idx = records.firstIndex(where: { $0.conversationID == id }) else { return }
        let hadScheduledWake = records[idx].wakeAt != nil || records[idx].resetAt != nil
        let hadUnscheduledLimit = records[idx].unscheduledLimitKind != nil || isPersistedUnscheduledStopped(records[idx])
        guard hadScheduledWake || hadUnscheduledLimit else { return }
        let attempts = records[idx].attempts
        records[idx].wakeAt = nil
        records[idx].resetAt = nil
        records[idx].unscheduledLimitKind = nil
        clearPersistedUnscheduledStopped(at: idx)
        if save() {
            if hadScheduledWake {
                EventLog.log("額度續做", "\(Self.shortTag(id))：因「\(reason)」取消本次排程時間（保留已用次數 \(attempts)/\(Self.maxAttempts)）")
            } else {
                EventLog.log("額度續做", "\(Self.shortTag(id))：因「\(reason)」清除未排程限額狀態（保留已用次數 \(attempts)/\(Self.maxAttempts)）")
            }
        } else {
            handleCancelSaveFailure(for: id, reason: reason, resetAttempts: false, unscheduledStopped: false)
        }
    }

    @discardableResult
    func tick(now explicitNow: Date? = nil) -> [UUID] {
        guard !protectOriginal, !suspended else { return [] }
        if unsaved, !save() {
            return []
        }

        let now = explicitNow ?? nowProvider()
        advanceZeroedWakes(now: now)
        let dueIDs = records
            .filter { record in
                guard accountID(record.conversationID) == nil, !unscheduledRateLimitIDs.contains(record.conversationID),
                      record.unscheduledLimitKind == nil,
                      record.unscheduledStopped != true,
                      let wakeAt = record.wakeAt else { return false }
                return wakeAt <= now
            }
            .sorted { lhs, rhs in
                let lw = lhs.wakeAt ?? .distantFuture
                let rw = rhs.wakeAt ?? .distantFuture
                if lw != rw { return lw < rw }
                return lhs.conversationID.uuidString < rhs.conversationID.uuidString
            }
            .map(\.conversationID)

        var deliveredIDs: [UUID] = []

        for id in dueIDs {
            guard let idx = records.firstIndex(where: { $0.conversationID == id }),
                  !unscheduledRateLimitIDs.contains(id),
                  records[idx].unscheduledLimitKind == nil,
                  records[idx].unscheduledStopped != true,
                  let dueAt = records[idx].wakeAt,
                  dueAt <= now else {
                continue
            }

            if records[idx].attempts >= Self.maxAttempts {
                unscheduledRateLimitIDs.insert(id)
                records[idx].wakeAt = nil
                records[idx].resetAt = nil
                records[idx].unscheduledStopped = true
                if !save() {
                    handleCancelSaveFailure(for: id, reason: "已達自動接續上限", resetAttempts: false, unscheduledStopped: true, at: now)
                }
                continue
            }

            // 超過 6 小時：不送，標記並寫待讀通知
            if now.timeIntervalSince(dueAt) > Self.maxOverdueSeconds {
                unscheduledRateLimitIDs.insert(id)
                records[idx].wakeAt = nil
                records[idx].resetAt = nil
                records[idx].expiredNotifiedAt = now
                records[idx].unscheduledStopped = true
                if !save() {
                    handleCancelSaveFailure(for: id, reason: "排程已超過 6 小時", resetAttempts: false, unscheduledStopped: true, at: now)
                }
                EventLog.log("額度續做", "\(Self.shortTag(id))：已超過重置排程 6 小時，略過本次自動接續")
                notifyPane(id, "5 小時額度接續已超過 6 小時（可能因電腦休眠過久），本次未自動送出。", true)
                continue
            }

            switch preflight(id) {
            case .drop(let reason):
                records.remove(at: idx)
                deferredLogReasons.removeValue(forKey: id)
                unscheduledRateLimitIDs.remove(id)
                let prefix = "\(id.uuidString.lowercased())|"
                unparseableNotifiedKeys = unparseableNotifiedKeys.filter { !$0.hasPrefix(prefix) }
                if !save() {
                    handleCancelSaveFailure(for: id, reason: reason, resetAttempts: true, at: now)
                }
                EventLog.log("額度續做", "\(Self.shortTag(id))：送前檢查已不符合條件（\(reason)），移除紀錄")
                continue

            case .cancelKeepAttempts(let reason):
                let attempts = records[idx].attempts
                records[idx].wakeAt = nil
                records[idx].resetAt = nil
                clearPersistedUnscheduledStopped(at: idx)
                deferredLogReasons.removeValue(forKey: id)
                unscheduledRateLimitIDs.insert(id)
                if !save() {
                    handleCancelSaveFailure(for: id, reason: reason, resetAttempts: false, unscheduledStopped: false, at: now)
                }
                EventLog.log("額度續做", "\(Self.shortTag(id))：送前檢查已不符合條件（\(reason)），取消本次排程時間（保留已用次數 \(attempts)/\(Self.maxAttempts)）")
                continue

            case .deferRetry(let reason):
                if deferredLogReasons[id] != reason {
                    deferredLogReasons[id] = reason
                    EventLog.log("額度續做", "\(Self.shortTag(id))：暫緩送出（\(reason)）")
                }
                continue

            case .ready:
                deferredLogReasons.removeValue(forKey: id)
            }

            // 多格同時到點錯開至少 30 秒
            if let last = lastGlobalSendAt, now.timeIntervalSince(last) < Self.staggerSeconds {
                continue
            }

            // 嘗試次數先落盤再送出；寫檔失敗就不送並回滾記憶體
            let previous = records[idx]
            records[idx].attempts = previous.attempts + 1
            records[idx].lastAttemptAt = now
            records[idx].wakeAt = nil
            records[idx].resetAt = nil
            records[idx].expiredNotifiedAt = nil
            clearPersistedUnscheduledStopped(at: idx)

            guard save() else {
                records[idx] = previous
                EventLog.log("額度續做", "\(Self.shortTag(id))：寫入 quota-wakes.json 失敗，為避免重送本次不送出")
                return deliveredIDs
            }

            lastGlobalSendAt = now
            let attemptNo = records[idx].attempts
            if deliver(id, Self.continueMessage) {
                unscheduledRateLimitIDs.remove(id)
                EventLog.log("額度續做", "\(Self.shortTag(id))：已送出自動接續提示（第 \(attemptNo)/\(Self.maxAttempts) 次）")
                notifyPane(id, "額度已重置，已送出自動接續提示（第 \(attemptNo)/\(Self.maxAttempts) 次）。", false)
                deliveredIDs.append(id)
            } else {
                unscheduledRateLimitIDs.insert(id)
                EventLog.log("額度續做", "\(Self.shortTag(id))：自動接續提示送出失敗（第 \(attemptNo)/\(Self.maxAttempts) 次已計次）")
                notifyPane(id, "額度已重置，但自動接續提示送出失敗，請手動確認狀態。", true)
            }
        }

        return deliveredIDs
    }

    /// 額度提早歸零時，把還在等的排程提前到現在；送出前檢查、錯開間隔與次數上限都照原流程。
    private func advanceZeroedWakes(now: Date) {
        for idx in records.indices {
            let record = records[idx]
            guard record.earlyWakeAt == nil, let wakeAt = record.wakeAt, wakeAt > now,
                  isWaitingForQuotaReset(record.conversationID, now: now),
                  accountID(record.conversationID) == nil, wasZeroed(record, now) else { continue }
            records[idx].earlyWakeAt = now
            records[idx].wakeAt = now
            guard save() else {
                records[idx] = record
                EventLog.log("額度續做", "\(Self.shortTag(record.conversationID))：額度已提早歸零，但寫入 quota-wakes.json 失敗，仍照原訂時間")
                continue
            }
            EventLog.log("額度續做", "\(Self.shortTag(record.conversationID))：額度已提早歸零，不等原訂的 \(Self.formatTime(wakeAt))，準備接續")
        }
    }

    // MARK: - 磁碟持久化

    private func applyPendingCancellationsToRecords() {
        for cancel in pendingCancellations {
            guard let idx = records.firstIndex(where: { $0.conversationID == cancel.conversationID }),
                  records[idx].lastHitAt <= cancel.cancelledAt else {
                continue
            }
            if cancel.resetAttempts {
                records.remove(at: idx)
            } else {
                records[idx].wakeAt = nil
                records[idx].resetAt = nil
                records[idx].unscheduledLimitKind = cancel.unscheduledLimitKind
                if cancel.unscheduledStopped == true {
                    records[idx].unscheduledStopped = true
                } else {
                    clearPersistedUnscheduledStopped(at: idx)
                }
            }
        }
    }

    private func handleCancelSaveFailure(
        for id: UUID,
        reason: String,
        resetAttempts: Bool,
        unscheduledLimitKind: QuotaWakeUnscheduledLimitKind? = nil,
        unscheduledStopped: Bool? = nil,
        notifyOnFailure: Bool = true,
        at explicitNow: Date? = nil
    ) {
        let now = explicitNow ?? nowProvider()
        if let idx = pendingCancellations.firstIndex(where: { $0.conversationID == id }) {
            pendingCancellations[idx].cancelledAt = max(pendingCancellations[idx].cancelledAt, now)
            pendingCancellations[idx].reason = reason
            pendingCancellations[idx].resetAttempts = pendingCancellations[idx].resetAttempts || resetAttempts
            pendingCancellations[idx].unscheduledLimitKind = pendingCancellations[idx].resetAttempts ? nil : unscheduledLimitKind
            pendingCancellations[idx].unscheduledStopped = pendingCancellations[idx].resetAttempts ? nil : unscheduledStopped
        } else {
            pendingCancellations.append(QuotaWakeCancellation(
                conversationID: id,
                cancelledAt: now,
                reason: reason,
                resetAttempts: resetAttempts,
                unscheduledLimitKind: resetAttempts ? nil : unscheduledLimitKind,
                unscheduledStopped: resetAttempts ? nil : unscheduledStopped
            ))
        }

        if savePendingCancellations() {
            EventLog.log("額度續做", "\(Self.shortTag(id))：因「\(reason)」取消自動接續，主檔寫入失敗已先寫入作廢紀錄（\(cancelledFileURL.lastPathComponent)），將於後續重試同步")
        } else {
            EventLog.log("額度續做", "\(Self.shortTag(id))：因「\(reason)」取消自動接續，但主檔與作廢紀錄均寫入失敗；本次不送出並持續重試")
            if notifyOnFailure {
                notifyPane(id, "已取消本次自動接續（\(reason)），但寫入磁碟失敗；本次不會送出且會自動重試存檔，若在恢復前重開 codenv，舊排程可能再次出現。", true)
            }
        }
    }

    @discardableResult
    private func save() -> Bool {
        guard !protectOriginal else { return false }
        let encoder = Self.makeEncoder()

        let payload = FilePayload(version: 1, records: records)
        guard let data = try? encoder.encode(payload) else {
            unsaved = true
            EventLog.log("額度續做", "quota-wakes.json 編碼失敗")
            return false
        }

        let ok = atomicWrite(data, to: fileURL, tempPrefix: ".quota-wakes", logLabel: "quota-wakes.json")
        unsaved = !ok
        if ok {
            pendingCancellations.removeAll()
            clearCancelledFile()
        }
        return ok
    }

    @discardableResult
    private func savePendingCancellations() -> Bool {
        guard !protectOriginal else { return false }
        let encoder = Self.makeEncoder()
        let payload = CancellationFilePayload(version: 1, cancellations: pendingCancellations)
        guard let data = try? encoder.encode(payload) else {
            EventLog.log("額度續做", "\(cancelledFileURL.lastPathComponent) 編碼失敗")
            return false
        }
        return atomicWrite(data, to: cancelledFileURL, tempPrefix: ".quota-wakes-cancelled", logLabel: cancelledFileURL.lastPathComponent)
    }

    private func clearCancelledFile() {
        var st = stat()
        guard lstat(cancelledFileURL.path, &st) == 0 else { return }
        if Darwin.unlink(cancelledFileURL.path) != 0, errno != ENOENT {
            EventLog.log("額度續做", "清除 \(cancelledFileURL.lastPathComponent) 失敗（errno=\(errno)）")
        }
    }

    private func atomicWrite(_ data: Data, to targetURL: URL, tempPrefix: String, logLabel: String) -> Bool {
        if let writeOverride {
            let ok = writeOverride(data, targetURL)
            if !ok {
                EventLog.log("額度續做", "\(logLabel) 寫入失敗（writeOverride）")
            }
            return ok
        }

        let dir = targetURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            EventLog.log("額度續做", "無法建立 \(logLabel) 目錄：\(error.localizedDescription)")
            return false
        }

        var st = stat()
        if lstat(targetURL.path, &st) == 0 {
            let fmt = st.st_mode & S_IFMT
            if fmt != S_IFREG || (st.st_mode & 0o222) == 0 || Darwin.access(targetURL.path, W_OK) != 0 {
                EventLog.log("額度續做", "\(logLabel) 不可寫入（或非一般檔案），存檔失敗")
                return false
            }
        } else if errno != ENOENT {
            EventLog.log("額度續做", "檢查 \(logLabel) 失敗（errno=\(errno)）")
            return false
        }

        let tmpURL = dir.appendingPathComponent("\(tempPrefix).\(getpid()).\(UUID().uuidString.prefix(8)).tmp")
        let fd = Darwin.open(tmpURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            EventLog.log("額度續做", "無法建立 \(logLabel) 暫存檔（errno=\(errno)）")
            return false
        }

        var writeOK = false
        defer {
            Darwin.close(fd)
            if !writeOK {
                Darwin.unlink(tmpURL.path)
            }
        }

        _ = fchmod(fd, 0o600)
        let bytesWritten: Bool = data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return true }
            var offset = 0
            while offset < rawBuf.count {
                let n = Darwin.write(fd, base + offset, rawBuf.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            return true
        }
        guard bytesWritten else {
            EventLog.log("額度續做", "寫入 \(logLabel) 暫存檔失敗（errno=\(errno)）")
            return false
        }
        if fcntl(fd, F_FULLFSYNC) != 0 {
            _ = Darwin.fsync(fd)
        }
        guard Darwin.rename(tmpURL.path, targetURL.path) == 0 else {
            EventLog.log("額度續做", "替換 \(logLabel) 失敗（errno=\(errno)）")
            return false
        }
        writeOK = true
        return true
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    private static func shortTag(_ id: UUID) -> String {
        "對話 \(id.uuidString.prefix(8).uppercased())"
    }

    private static func formatTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }
}

extension Store {
    /// 只有「未封存且為 Claude 的總指揮（SessionLayout.chief）或區長（ConvGroup.areaLeadID）」才具有額度自動接續資格。
    func quotaWakeRole(for id: UUID) -> QuotaWakeRole? {
        guard let c = conversation(id), c.claudeAccountID == nil,
              Store.isChat(c),
              !isArchived(c),
              c.modelCategory == "claude" else {
            return nil
        }
        if activeCommanderSession(forChief: id) != nil {
            return .commander
        }
        if areaLeadContext(caller: id.uuidString) != nil {
            return .areaLead
        }
        return nil
    }
}
