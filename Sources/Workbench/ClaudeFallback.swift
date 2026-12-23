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
    var used: Int? = nil    // 切出時那個窗口已用的百分比；舊紀錄或當時沒有可信讀數就是 nil

    /// 一次掉這麼多點就是歸零，不是四捨五入的抖動。
    static let zeroedDrop = 10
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
        if let reset = trip.reset, now >= reset, read >= reset { return true }
        if trip.reset != nil, !usage.wasZeroed(trip.window, from: trip.used) { return false }
        // 沒有重置時間，或官方提早重置（額外重置不改原訂時間）：切出半小時後的讀數，
        // 兩個窗口都要剩 25% 以上（和切去備援同一門檻），避免剛切回又撞限。
        return read >= trip.left.addingTimeInterval(1800) && usage.available(now, reserve: 25) == nil
    }
}

extension ClaudeUsageSnapshot {
    func window(_ kind: MaxWindow) -> ClaudeUsageWindow? {
        windows.first { $0.name == (kind == .five ? "session" : "week (all models)") }
    }
    /// 可信的已用百分比：讀數新鮮、沒有錯誤，而且這個窗還沒過重置時間；否則 nil（未知）。
    func freshUsed(_ kind: MaxWindow, now: Date) -> Int? {
        guard let readAt, readAt <= now, now.timeIntervalSince(readAt) < 300, !isStale, error == nil,
              let w = window(kind), (0...100).contains(w.usedPercent),
              w.resetAt.map({ $0 > now }) ?? (w.usedPercent == 0) else { return nil }
        return w.usedPercent
    }
    /// 原訂重置時間還沒到，讀數卻顯示用量歸零過（官方額外重置）。只看「剩很多」不夠：
    /// 限額事件可能比用量讀數早到，讀數本來就不高時不能當成恢復，否則會來回切。
    /// used＝撞限當時的已用百分比，未知時要更嚴格：接近 0 才算。這次讀不到那個窗就沒有證據。
    func wasZeroed(_ kind: MaxWindow, from used: Int?) -> Bool {
        guard let now = window(kind)?.usedPercent else { return false }
        guard let used else { return now <= MaxTrip.zeroedDrop }
        return used - now >= MaxTrip.zeroedDrop
    }
    /// 等 5 小時重置的聊天室能不能提早接續：和提早切回同一套證據，讀數要晚於撞限，兩窗都剩 25% 以上。
    func confirmsEarlyReset(of record: QuotaWakeRecord, now: Date) -> Bool {
        guard let readAt, readAt > record.lastHitAt, available(now, reserve: 25) == nil else { return false }
        return wasZeroed(.five, from: record.used)
    }
    func available(_ now: Date, reserve: Int) -> String? {
        guard let readAt, readAt <= now, now.timeIntervalSince(readAt) < 300,
              !isStale, error == nil else { return "額度資料未知或過期" }
        for kind in [MaxWindow.five, .weekly] {
            // 方案可能沒有 5 小時限制（例如 Ultra），整個窗不存在不算缺資料；那行讀壞時解析會整份拒收。
            if kind == .five, window(kind) == nil { continue }
            guard let w = window(kind), (0...100).contains(w.usedPercent),
                  w.resetAt.map({ $0 > now }) ?? (w.usedPercent == 0) else { return "額度窗口缺漏或過期" }
            let name = kind == .five ? "5 小時" : "每週"
            if w.usedPercent == 100 { return name + "額度已用完" }
            if 100 - w.usedPercent < reserve { return name + "剩餘低於 \(reserve)%" }
        }
        return nil
    }
}

extension QuotaWakeStore {
    /// 撞限時記下預設帳號的 5 小時用量，之後用同一份讀數判斷有沒有提早歸零。
    func useDefaultClaudeUsage() {
        fiveHourUsed = { ClaudeAccountUsage.shared.snapshot(for: nil).freshUsed(.five, now: $0) }
        wasZeroed = { ClaudeAccountUsage.shared.snapshot(for: nil).confirmsEarlyReset(of: $0, now: $1) }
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
