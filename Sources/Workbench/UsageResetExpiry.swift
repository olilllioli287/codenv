import Foundation

// 重置時刻早於「現在」的處理：顯示端一律在畫的當下比對（資料建立時還在未來、放著就過期），
// 過了重置點的來源再補查一次。

extension UsageBucket {
    /// 重置時刻是否已過（含資料建立時就標好的 `isExpiredReset`）。
    func isResetExpired(now: Date) -> Bool {
        if isExpiredReset { return true }
        guard let reset = UsageMonitor.validResetDate(resetAt) else { return false }
        return reset <= now
    }

    func markingExpired(now: Date) -> UsageBucket {
        var copy = self
        copy.isExpiredReset = isResetExpired(now: now)
        return copy
    }
}

extension UsageGlanceGroup {
    /// 底列與左下角摘要：過了重置點的項目改成過期（顯示「—」與「已重置，待更新」）。
    func markingExpired(now: Date) -> UsageGlanceGroup {
        UsageGlanceGroup(
            key: key, name: name, symbol: symbol,
            items: items.map { item in
                UsageGlanceItem(tag: item.tag, what: item.what, bucket: item.bucket?.markingExpired(now: now),
                                detail: item.detail, short: item.short)
            },
            footer: footer, accountLabel: accountLabel, statusText: statusText,
            othersText: othersText, staleText: staleText
        )
    }
}

extension ExtraKeyPools {
    static func kaggleNote(_ row: KaggleQuotaLine, now: Date) -> String {
        let remaining = String(format: "%.2f", row.remaining)
        let total = String(format: "%.2f", row.total)
        let refresh = UsageMonitor.validResetDate(row.refreshAt).map {
            $0 <= now ? "，" + L("已重置，待更新") : "，下次重置 \(PoolUsageSnapshot.shortDateTime($0))"
        } ?? ""
        return "每週 \(row.resource) 剩 \(remaining)／\(total) 小時\(refresh)"
    }
}

extension ExtraKeyPool {
    /// Kaggle 的重置時間寫在附註裡（查詢當下組好的），顯示時過了就換掉；其他附註原樣。
    func displayNotes(now: Date) -> [String] {
        notes.enumerated().map { index, note in
            guard name == "Kaggle", index < kaggleQuotas.count,
                  let refresh = UsageMonitor.validResetDate(kaggleQuotas[index].refreshAt), refresh <= now else { return note }
            return ExtraKeyPools.kaggleNote(kaggleQuotas[index], now: now)
        }
    }

    /// 過了重置點可以安全補查的時間點。Groq 除外：它的探測會吃每日請求次數，而且每次回應都帶一個
    /// 幾秒到幾分鐘後的新回補點，照回補點補查等於不停探測；維持 30 分鐘快取，只標過期。
    var requeryableResetPoints: [Date] {
        guard name != "Groq" else { return [] }
        return allResetPoints
    }

    var allResetPoints: [Date] {
        buckets.compactMap(\.resetAt) + kaggleQuotas.compactMap(\.refreshAt)
    }
}

extension UsageMonitor {
    /// 兩次「因重置點而補查」之間的最短間隔（保險絲：就算某來源每次都回一個馬上到期的時間，也不會一直打）。
    static let resetRequeryMinimumGap: TimeInterval = 5 * 60

    /// 有重置點落在「上次查詢之後、現在之前」才需要補查；查過之後同一個點就比查詢時間早，不會再觸發。
    static func resetRequeryDue(points: [Date], lastAttempt: Date?, lastRequery: Date?, now: Date) -> Bool {
        guard let lastAttempt else { return false }
        if let lastRequery, now.timeIntervalSince(lastRequery) < resetRequeryMinimumGap { return false }
        return points.contains { validResetDate($0) != nil && $0 > lastAttempt && $0 <= now }
    }

    /// `refresh(includeExtraKeys: false)` 主流程（Claude／Codex／Copilot）會重查的重置點。
    var coreResetPoints: [Date] {
        (buckets + codexBuckets + copilotBuckets + codexAccounts.flatMap(\.buckets)).compactMap(\.resetAt)
    }

    /// 同一次 `refresh` 裡獨立的 agy 分支會重查的重置點。
    var agyResetPoints: [Date] {
        let perAccount = agySwapAccounts.flatMap(\.buckets) + magpieAccounts.flatMap { Array($0.buckets.values) }
        return (agyBuckets + perAccount).compactMap(\.resetAt)
    }
}
