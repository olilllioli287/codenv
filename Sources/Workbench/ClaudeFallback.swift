import Foundation

enum MaxWindow: String, Codable {
    case weekly, five, daily
    static let dailyPoints = 12
    var title: String {
        switch self {
        case .weekly: return "每週額度已用完"
        case .five: return "5 小時額度已用完"
        case .daily: return "今日合計已增加 \(MaxWindow.dailyPoints) 個百分點"
        }
    }
}

struct MaxTrip: Codable, Hashable {
    let target: UUID
    let session: UUID
    let window: MaxWindow
    let left: Date
    var reset: Date?
}

extension Conversation {
    var configuredBackup: UUID? { claudeFallbackID ?? maxTrip?.target }
    func permits(_ window: MaxWindow) -> Bool {
        guard configuredBackup != nil else { return false }
        switch window {
        // 沒寫過開關的舊格子預設開啟；切出後備援 ID 會清掉，仍要靠它走到切回。
        case .weekly: return fallbackWeekly ?? true
        case .five: return fallbackFive == true
        case .daily: return fallbackDaily == true
        }
    }
    func atSwitchLimit(_ now: Date) -> Bool {
        (automaticMoves ?? []).filter { Calendar.current.isDate($0, inSameDayAs: now) }.count >= 4
    }
    mutating func noteMove(_ now: Date) {
        automaticMoves = (automaticMoves ?? []).filter { Calendar.current.isDate($0, inSameDayAs: now) } + [now]
    }
    func canReturn(_ now: Date, usage: ClaudeUsageSnapshot, overBudget: Bool) -> Bool {
        guard let trip = maxTrip, trip.target == claudeAccountID, trip.session == claudeSession,
              now.timeIntervalSince(trip.left) >= 1800, !atSwitchLimit(now),
              let read = usage.readAt, read > trip.left, usage.available(now, reserve: 1) == nil,
              !permits(.daily) || !overBudget else { return false }
        if let reset = trip.reset { return now >= reset && read >= reset }
        // 沒有重置時間時不只看冷卻時間：切出半小時後的讀數，兩個窗口都要剩 25% 以上（和切去備援同一門檻）。
        return read >= trip.left.addingTimeInterval(1800) && usage.available(now, reserve: 25) == nil
    }
}

extension ClaudeUsageSnapshot {
    func window(_ kind: MaxWindow) -> ClaudeUsageWindow? {
        windows.first { $0.name == (kind == .five ? "session" : "week (all models)") }
    }
    func available(_ now: Date, reserve: Int) -> String? {
        guard let readAt, readAt <= now, now.timeIntervalSince(readAt) < 300,
              !isStale, error == nil else { return "額度資料未知或過期" }
        for kind in [MaxWindow.five, .weekly] {
            guard let w = window(kind), (0...100).contains(w.usedPercent),
                  w.resetAt.map({ $0 > now }) ?? (w.usedPercent == 0) else { return "額度窗口缺漏或過期" }
            let name = kind == .five ? "5 小時" : "每週"
            if w.usedPercent == 100 { return name + "額度已用完" }
            if 100 - w.usedPercent < reserve { return name + "剩餘低於 \(reserve)%" }
        }
        return nil
    }
}

extension ClaudeAccountUsage {
    func backupBlock(_ id: UUID, now: Date) -> String? {
        if waitingForFreshUsage(id) { return "仍在限額中，等待新讀數" }
        return snapshot(for: id).available(now, reserve: 25)
    }
}

extension Workspace {
    /// 有排程、交接或仍有效的額度喚醒時，不准自動或手動切帳。
    func blocksAccountSwitch(_ id: UUID) -> Bool {
        // 只剩次數或每週提醒的紀錄不算排程。
        hasScheduleOrHandoff(id) || quotaWakes?.isWaitingForQuotaReset(id) == true
    }
}
