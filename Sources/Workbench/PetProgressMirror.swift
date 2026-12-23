import Foundation
import CoreFoundation
import Darwin
import SwiftUI

/// 提供現在時間的協定，讓純邏輯與計時清理在測試中可注入假時鐘。
/// 所有經過時間（逾時、打勾保留、已結束表、限流、節流、已跑時間）一律以單調時鐘計算，不受系統牆鐘調整影響。
protocol PetProgressClock {
    /// 單調遞增秒數（macOS 為 `clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)` 換算成秒，包含休眠時間）。
    func monotonicSeconds() -> TimeInterval
    /// 牆鐘 Unix 秒數：僅用於將通知中的 `started` Unix 時間戳換算成單調秒數，絕不用於經過時間比較。
    func wallSeconds() -> TimeInterval
}

struct SystemPetProgressClock: PetProgressClock {
    func monotonicSeconds() -> TimeInterval {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000.0
    }

    func wallSeconds() -> TimeInterval {
        Date().timeIntervalSince1970
    }
}

/// 通知來源協定，讓單元測試不碰系統 DistributedNotificationCenter。
protocol PetProgressNotificationSource: AnyObject {
    func subscribe(
        name: String,
        handler: @escaping ([AnyHashable: Any]) -> Void
    ) -> AnyObject
    func unsubscribe(_ token: AnyObject)
}

/// 使用 DistributedNotificationCenter 且固定 suspensionBehavior = .deliverImmediately，
/// 避免 App 非作用中時系統合併多筆通知造成遺失。
final class DistributedPetProgressNotificationSource: PetProgressNotificationSource {
    private final class ObserverProxy: NSObject {
        let handler: ([AnyHashable: Any]) -> Void

        init(handler: @escaping ([AnyHashable: Any]) -> Void) {
            self.handler = handler
        }

        @objc func handle(_ notification: Notification) {
            handler(notification.userInfo ?? [:])
        }
    }

    private let center: DistributedNotificationCenter

    init(center: DistributedNotificationCenter = .default()) {
        self.center = center
    }

    func subscribe(
        name: String,
        handler: @escaping ([AnyHashable: Any]) -> Void
    ) -> AnyObject {
        let proxy = ObserverProxy(handler: handler)
        center.addObserver(
            proxy,
            selector: #selector(ObserverProxy.handle(_:)),
            name: Notification.Name(name),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        return proxy
    }

    func unsubscribe(_ token: AnyObject) {
        center.removeObserver(token)
    }
}

/// 單元測試環境下的靜默來源（讓 shared 單例不訂閱宿主系統通知）。
final class NoopPetProgressNotificationSource: PetProgressNotificationSource {
    private final class Token {}
    func subscribe(name: String, handler: @escaping ([AnyHashable: Any]) -> Void) -> AnyObject { Token() }
    func unsubscribe(_ token: AnyObject) {}
}

/// 長任務鏡像的獨立資料型別（不重用 RunningActivityEntry，避免非選填 conversationID 限制）。
struct PetProgressTask: Identifiable, Equatable {
    let id: String
    var label: String
    /// 單調時鐘座標下的開始秒數；第 1 期無 started 的中途接手任務為 nil（已跑時間顯示「—」）。
    var startedAtMono: TimeInterval?
    /// 單調時鐘座標下最後一次收到通知的秒數。
    var lastSeenAtMono: TimeInterval
    var eta: TimeInterval?
    var total: Int?
    var done: Int?
    /// 單調時鐘座標下收到 done 的秒數。
    var finishedAtMono: TimeInterval?
    /// 預留第 2 期歸屬用；第 1 期僅做嚴格解析與驗證。
    var claudePID: Int32?

    var isDone: Bool { finishedAtMono != nil }

    /// 比較所有與畫面顯示／歸屬相關的欄位（刻意排除僅供逾時清理的內部時間戳 `lastSeenAtMono`）。
    func hasSameDisplayFields(as other: PetProgressTask) -> Bool {
        id == other.id
            && label == other.label
            && startedAtMono == other.startedAtMono
            && eta == other.eta
            && total == other.total
            && done == other.done
            && finishedAtMono == other.finishedAtMono
            && claudePID == other.claudePID
    }

    static func hasSameDisplayTasks(_ lhs: [PetProgressTask], _ rhs: [PetProgressTask]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { $0.hasSameDisplayFields(as: $1) }
    }
}

/// 單列長任務在特定時間點的顯示快照（純計算，可供 UI 與單測共用）。
struct PetProgressDisplaySnapshot: Identifiable, Equatable {
    let id: String
    let label: String
    let isDone: Bool
    let statusText: String
    /// 有 total 或有 eta 時提供 0.0...1.0 比例（進行中上限 0.99，done 為 1.0）；兩者皆無時為 nil。
    let ratio: Double?
    /// 僅「無 total、有 eta、未 done 且已超過預計時間」時為 true。
    let isOverdue: Bool
}

/// 第 2 期長任務歸屬資訊（純資料，供分流、前綴組字與 UI 顯示使用）。
struct PetProgressOwnerInfo: Equatable {
    let conversationID: UUID
    let chatTitle: String
}

/// 留在「長任務」區顯示的單筆項目（可能帶不可見聊天室前綴，或不帶前綴）。
struct PetProgressSectionItem: Identifiable, Equatable {
    let task: PetProgressTask
    /// 歸屬到不可見聊天室時為該聊天室 ID；無歸屬（沒 pid／對不到／已封存／草稿）為 nil。
    let ownerConversationID: UUID?
    /// 不可見聊天室的原始標題（組前綴用）；無歸屬為 nil。
    let ownerChatTitle: String?

    var id: String { task.id }
}

/// 長任務歸屬分流結果：
/// - `attachedByChat`: 對得到有效（非封存、非草稿）聊天室且在 `visibleChatIDs` 內 → 掛到那一格底下（保持任務原順序）。
/// - `sectionItems`: 對得到但不在 `visibleChatIDs`（加前綴），或無歸屬（不加前綴）→ 留在「長任務」區（保持任務原順序）。
struct PetProgressPartition: Equatable {
    let attachedByChat: [UUID: [PetProgressTask]]
    let sectionItems: [PetProgressSectionItem]

    static let empty = PetProgressPartition(attachedByChat: [:], sectionItems: [])

    func attachedTasks(for chatID: UUID) -> [PetProgressTask] {
        attachedByChat[chatID] ?? []
    }

    var sectionCount: Int { sectionItems.count }
}

/// 右欄「正在跑」標題計數與展開判斷的純邏輯。
enum RunningPanelHeaderLogic {
    /// 計算「回合已閒置，且所有正在跑項目全是被隱藏的 `pet-progress watch` 列、且沒有掛載長任務」的可見聊天室數。
    /// 不修改 `RunningActivitySummary.activeChatCount`，於檢視層從標題計數 n 扣掉，保持 n 與畫面一致。
    static func hiddenWatchOnlyChatCount(
        visibleChatIDs: [UUID],
        showsLongTasks: Bool = true,
        isIdle: (UUID) -> Bool,
        runningItems: (UUID) -> [RunningItem],
        hasAttachedLongTask: (UUID) -> Bool = { _ in false }
    ) -> Int {
        guard showsLongTasks else { return 0 }
        return visibleChatIDs.filter { id in
            guard isIdle(id), !hasAttachedLongTask(id) else { return false }
            let items = runningItems(id)
            guard !items.isEmpty else { return false }
            return PetProgressStateMachine.visibleRunningItems(items, hideWatch: true).isEmpty
        }.count
    }

    /// 計算「回合已閒置、原本沒有任何 RunningItem（未計入 `activeChatCount`），但因掛載了長任務而顯示在畫面」的可見聊天室數。
    static func attachedOnlyIdleChatCount(
        visibleChatIDs: [UUID],
        showsLongTasks: Bool = true,
        isIdle: (UUID) -> Bool,
        runningItems: (UUID) -> [RunningItem],
        hasAttachedLongTask: (UUID) -> Bool
    ) -> Int {
        guard showsLongTasks else { return 0 }
        return visibleChatIDs.filter { id in
            isIdle(id) && runningItems(id).isEmpty && hasAttachedLongTask(id)
        }.count
    }

    /// 一格裡有 N 個工作就算 N（沒有工作、只有主對話在忙算 1）：基本數已經每格算 1，這裡補上其餘的
    static func extraRows(itemCounts: [Int]) -> Int { itemCounts.reduce(0) { $0 + max(0, $1 - 1) } }

    static func totalCount(
        activeChats: Int,
        hiddenWatchOnlyChats: Int = 0,
        attachedOnlyIdleChats: Int = 0,
        aggregatedCount: Int,
        longTaskCount: Int,
        extraRows: Int = 0
    ) -> Int {
        let visibleActiveChats = max(0, max(0, activeChats) - max(0, hiddenWatchOnlyChats)) + max(0, attachedOnlyIdleChats)
        return visibleActiveChats + max(0, aggregatedCount) + max(0, longTaskCount) + max(0, extraRows)
    }

    static func isExpanded(userOverride: Bool?, totalCount: Int) -> Bool {
        userOverride ?? (totalCount > 0)
    }
}

/// 純邏輯狀態機：負責通知解析、任務表、已結束表、容量與流量上限、打勾 3 秒與逾時清理、診斷計數。
struct PetProgressStateMachine {
    static let defaultNotificationName = "com.local.desktoppet.progress"
    static let notificationNameEnvKey = "CODENV_PET_PROGRESS_NAME"
    static let maxActiveTasks = 50
    static let maxFinishedEntries = 200
    static let finishedRetentionSeconds: TimeInterval = 600
    static let doneRemovalDelaySeconds: TimeInterval = 3
    static let minIdleTimeoutSeconds: TimeInterval = 600
    static let maxMessagesPerSecond = 200
    static let maxIDLength = 80
    static let maxLabelLength = 80
    static let maxOwnerPrefixLength = 12
    static let invalidLogIntervalSeconds: TimeInterval = 60
    /// 通知中 `started`（Unix 秒）的合理下限：2020-01-01T00:00:00Z，避免 `started: 1` 這類異常值顯示數十萬小時。
    static let minStartedUnixSeconds: TimeInterval = 1_577_836_800
    /// 通知中 `started`（Unix 秒）允許最多超前本機牆鐘的容忍秒數，超出視為不合法時間戳。
    static let maxStartedFutureSkewSeconds: TimeInterval = 300
    private static let maxDisplaySeconds: TimeInterval = 365 * 10 * 86_400

    private(set) var taskOrder: [String] = []
    private(set) var tasksByID: [String: PetProgressTask] = [:]
    private(set) var finishedOrder: [String] = []
    private(set) var finishedAtMonoByID: [String: TimeInterval] = [:]

    private var rateWindowSecond: Int64?
    private var rateWindowCount = 0

    private var invalidCountPending = 0
    private var lastInvalidLogAtMono: TimeInterval?

    var tasks: [PetProgressTask] {
        taskOrder.compactMap { tasksByID[$0] }
    }

    var activeCount: Int { tasksByID.count }

    static func resolvedNotificationName(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let raw = environment[notificationNameEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return raw
        }
        return defaultNotificationName
    }

    /// 檢查真正的 shell 指令字串是否以 `pet-progress watch` 開頭。
    static func isPetProgressWatchCommand(_ command: String) -> Bool {
        let raw = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return false }
        let tokens = raw.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard tokens.count >= 2 else { return false }
        let first = tokens[0].trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        let second = tokens[1].trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        let executable = (first as NSString).lastPathComponent
        return executable == "pet-progress" && second == "watch"
    }

    /// 判斷是否為應隱藏的「pet-progress watch」背景 Bash 列（其他背景 Bash 一律保留）。
    /// 僅使用真正的 `item.command` 判定；拿不到 `command` 時不退回描述 `item.text`，避免誤藏一般工作。
    static func isHiddenWatchItem(_ item: RunningItem) -> Bool {
        guard item.background, item.kind == "bash", let cmd = item.command else { return false }
        return isPetProgressWatchCommand(cmd)
    }

    static func visibleRunningItems(_ items: [RunningItem], hideWatch: Bool = true) -> [RunningItem] {
        guard hideWatch else { return items }
        return items.filter { !isHiddenWatchItem($0) }
    }

    /// 對彙總清單（`RunningActivitySummary.aggregatedEntries`）套用同一條 `pet-progress watch` 隱藏規則。
    /// 不改動 `RunningActivitySummary.aggregatedEntries` 本身；僅在 `hideWatch == true` 且能對回對應 `RunningItem`（具真正 `command`）時隱藏。
    static func visibleAggregatedEntries(
        _ entries: [RunningActivityEntry],
        hideWatch: Bool = true,
        runningItemsForConversation: (UUID) -> [RunningItem]
    ) -> [RunningActivityEntry] {
        guard hideWatch else { return entries }
        var cache: [UUID: [String: RunningItem]] = [:]
        return entries.filter { entry in
            guard entry.kind == "bash" else { return true }
            let prefix = "\(entry.conversationID)-"
            guard entry.id.hasPrefix(prefix) else { return true }
            let itemID = String(entry.id.dropFirst(prefix.count))
            let itemsByID: [String: RunningItem]
            if let cached = cache[entry.conversationID] {
                itemsByID = cached
            } else {
                let mapped = Dictionary(
                    runningItemsForConversation(entry.conversationID).map { ($0.id, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                cache[entry.conversationID] = mapped
                itemsByID = mapped
            }
            guard let item = itemsByID[itemID] else { return true }
            return !isHiddenWatchItem(item)
        }
    }

    /// 清理標籤：控制字元與換行換空格、去頭尾空白、空就改用 id、顯示截到 80 字。
    static func sanitizeLabel(_ raw: String?, fallbackID: String) -> String {
        let cleaned = cleanText(raw ?? "")
        if !cleaned.isEmpty {
            return String(cleaned.prefix(maxLabelLength))
        }
        let cleanedID = cleanText(fallbackID)
        return String(cleanedID.prefix(maxLabelLength))
    }

    /// 格式化不可見聊天室前綴：清理控制字元與換行、去頭尾空白；最長 12 字（含「…」，以 Swift Character 截斷不截壞中文與 emoji）。
    static func formatOwnerPrefix(_ rawTitle: String) -> String? {
        let cleaned = cleanText(rawTitle)
        guard !cleaned.isEmpty else { return nil }
        guard cleaned.count > maxOwnerPrefixLength else { return cleaned }
        return String(cleaned.prefix(max(0, maxOwnerPrefixLength - 1))) + "…"
    }

    /// 組合最終顯示標籤：有聊天室前綴時為「<前綴> · <label>」，整條標籤仍受 80 字上限限制。
    static func formatDisplayLabel(taskLabel: String?, fallbackID: String, ownerChatTitle: String?) -> String {
        let baseLabel = sanitizeLabel(taskLabel, fallbackID: fallbackID)
        guard let ownerChatTitle, let prefix = formatOwnerPrefix(ownerChatTitle) else {
            return baseLabel
        }
        let combined = "\(prefix) · \(baseLabel)"
        return String(combined.prefix(maxLabelLength))
    }

    /// 依已登記 PID 與聊天室可見清單分流長任務：
    /// - 對得到有效聊天室且在 `visibleChatIDs` 內 → 掛在該格底下
    /// - 對得到有效聊天室但不在 `visibleChatIDs` → 留「長任務」區並附聊天室名
    /// - 沒有 `claude_pid` 或對不到（含已封存／草稿）→ 留「長任務」區且不加前綴
    /// 屬於別的總指揮的任務不會進到這裡，先由 `belongsToOtherCommander` 濾掉。
    static func partition(
        tasks: [PetProgressTask],
        visibleChatIDs: [UUID],
        resolveOwner: (Int32) -> PetProgressOwnerInfo?
    ) -> PetProgressPartition {
        let visibleSet = Set(visibleChatIDs)
        var attachedByChat: [UUID: [PetProgressTask]] = [:]
        var sectionItems: [PetProgressSectionItem] = []

        for task in tasks {
            if let pid = task.claudePID, let owner = resolveOwner(pid) {
                if visibleSet.contains(owner.conversationID) {
                    attachedByChat[owner.conversationID, default: []].append(task)
                } else {
                    sectionItems.append(
                        PetProgressSectionItem(
                            task: task,
                            ownerConversationID: owner.conversationID,
                            ownerChatTitle: owner.chatTitle
                        )
                    )
                }
            } else {
                sectionItems.append(
                    PetProgressSectionItem(
                        task: task,
                        ownerConversationID: nil,
                        ownerChatTitle: nil
                    )
                )
            }
        }
        return PetProgressPartition(attachedByChat: attachedByChat, sectionItems: sectionItems)
    }

    /// 從 `SessionActivity` 與 `Store` 解析有效的長任務歸屬（已封存或草稿聊天室視為對不到）。
    static func resolveEligibleOwner(
        forClaudePID pid: Int32,
        activity: SessionActivity,
        store: Store
    ) -> PetProgressOwnerInfo? {
        guard let convID = activity.conversationID(forClaudePID: pid),
              let conv = store.conversation(convID),
              conv.draft != true,
              !store.isArchived(conv) else {
            return nil
        }
        return PetProgressOwnerInfo(conversationID: convID, chatTitle: conv.title)
    }

    /// 右欄只列目前這個總指揮的長任務：任務的聊天室屬於別的總指揮就不列、也不計數。
    /// 照列的：沒選聊天室時、對不到聊天室的（沒 pid、手開終端機，藏了會找不到）、查不出總指揮的、以及就開在目前視窗裡的格子。
    /// 封存與草稿的聊天室查得出總指揮，一樣照這條判斷。桌寵旁的進度清單不經過這裡，仍是全部。
    static func belongsToOtherCommander(_ task: PetProgressTask, store: Store, activity: SessionActivity) -> Bool {
        guard let selected = store.selected, store.conversation(selected) != nil,
              let pid = task.claudePID,
              let owner = activity.conversationID(forClaudePID: pid),
              let commander = store.commander(of: owner)?.id,
              commander != store.commander(of: selected)?.id else { return false }
        return !(store.currentWindow?.root?.leaves ?? []).contains(owner)
    }

    static func partition(
        tasks: [PetProgressTask],
        store: Store,
        activity: SessionActivity,
        visibleChatIDs: [UUID]? = nil
    ) -> PetProgressPartition {
        let effectiveVisibleIDs: [UUID]
        if let visibleChatIDs {
            effectiveVisibleIDs = visibleChatIDs
        } else {
            let hasSelected = store.selected.flatMap(store.conversation) != nil
            effectiveVisibleIDs = hasSelected ? RunningActivitySummary.visibleChatIDs(store) : []
        }
        let shown = tasks.filter { !belongsToOtherCommander($0, store: store, activity: activity) }
        return partition(tasks: shown, visibleChatIDs: effectiveVisibleIDs) { pid in
            resolveEligibleOwner(forClaudePID: pid, activity: activity, store: store)
        }
    }

    static func cleanText(_ text: String) -> String {
        var out = String()
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            // 與第 1 期（main 2add31db）相同：將控制字元與換行換成空格，
            // 唯獨保留 ZWJ（U+200D）以免拆散複合 emoji 序列；其餘零寬與格式字元（U+200B／U+200C／U+FEFF／BiDi 等）仍照舊替換。
            let isZWJ = scalar.value == 0x200D
            if !isZWJ && (CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar)) {
                out.append(" ")
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0s" }
        let s = Int(min(seconds, maxDisplaySeconds))
        if s < 60 { return "\(s)s" }
        if s < 3600 {
            let m = s / 60
            let rem = s % 60
            return rem == 0 ? "\(m)m" : "\(m)m \(rem)s"
        }
        let h = s / 3600
        let m = (s % 3600) / 60
        return m == 0 ? "\(h)h" : "\(h)h \(m)m"
    }

    static func displaySnapshot(
        for task: PetProgressTask,
        nowMono: TimeInterval,
        ownerChatTitle: String? = nil
    ) -> PetProgressDisplaySnapshot {
        let displayLabel = formatDisplayLabel(taskLabel: task.label, fallbackID: task.id, ownerChatTitle: ownerChatTitle)
        let effectiveNowMono = task.finishedAtMono ?? nowMono
        let elapsed: TimeInterval? = task.startedAtMono.map { max(0, effectiveNowMono - $0) }
        let elapsedText: String = elapsed.map(formatDuration) ?? "—"

        if let total = task.total, total >= 1 {
            let shownDone = task.isDone ? total : min(max(0, task.done ?? 0), total)
            let ratio: Double = task.isDone
                ? 1.0
                : min(0.99, max(0.0, Double(shownDone) / Double(total)))
            return PetProgressDisplaySnapshot(
                id: task.id,
                label: displayLabel,
                isDone: task.isDone,
                statusText: "\(shownDone)/\(total)",
                ratio: ratio,
                isOverdue: false
            )
        }

        if let eta = task.eta, eta.isFinite, eta > 0 {
            let etaText = formatDuration(eta)
            if task.isDone {
                return PetProgressDisplaySnapshot(
                    id: task.id,
                    label: displayLabel,
                    isDone: true,
                    statusText: L("\(elapsedText)／\(etaText)"),
                    ratio: 1.0,
                    isOverdue: false
                )
            }
            if let elapsed {
                let overdue = elapsed > eta
                let ratio = min(0.99, max(0.0, elapsed / eta))
                let status = overdue
                    ? L("\(elapsedText)／\(etaText) · 已超過預計")
                    : L("\(elapsedText)／\(etaText)")
                return PetProgressDisplaySnapshot(
                    id: task.id,
                    label: displayLabel,
                    isDone: false,
                    statusText: status,
                    ratio: ratio,
                    isOverdue: overdue
                )
            }
            return PetProgressDisplaySnapshot(
                id: task.id,
                label: displayLabel,
                isDone: false,
                statusText: L("—／\(etaText)"),
                ratio: 0.0,
                isOverdue: false
            )
        }

        return PetProgressDisplaySnapshot(
            id: task.id,
            label: displayLabel,
            isDone: task.isDone,
            statusText: elapsedText,
            ratio: nil,
            isOverdue: false
        )
    }

    // MARK: 嚴格欄位解析

    /// 只接受真正的布林（NSNumber 且 CFGetTypeID == CFBooleanGetTypeID）；數字 1/0 一律回 nil。
    static func parseStrictBool(_ raw: Any?) -> Bool? {
        guard let raw, let n = raw as? NSNumber else { return nil }
        guard CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    /// 嚴格解析非布林整數；布林、小數、非有限數、超界（如 UInt64.max）、字串一律回 nil。
    static func parseStrictInt(_ raw: Any?) -> Int? {
        guard let raw, let n = raw as? NSNumber else { return nil }
        guard CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        if CFNumberIsFloatType(n) {
            let d = n.doubleValue
            guard d.isFinite, d.rounded(.towardZero) == d,
                  d >= Double(Int.min), d < Double(Int.max) else { return nil }
            return Int(d)
        }
        // 擋掉大於 Int64.max 的無號整數
        if n.compare(NSNumber(value: Int64.max)) == .orderedDescending ||
           n.compare(NSNumber(value: Int64.min)) == .orderedAscending {
            return nil
        }
        return Int(n.int64Value)
    }

    /// 嚴格解析非布林有限浮點數；布林、NaN、Infinity、字串一律回 nil。
    static func parseStrictDouble(_ raw: Any?) -> Double? {
        guard let raw, let n = raw as? NSNumber else { return nil }
        guard CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        guard d.isFinite else { return nil }
        return d
    }

    static func parseOptionalTotal(_ raw: Any?) -> Int? {
        guard let v = parseStrictInt(raw), v >= 1 else { return nil }
        return v
    }

    static func parseOptionalEta(_ raw: Any?) -> TimeInterval? {
        guard let v = parseStrictDouble(raw), v > 0 else { return nil }
        return v
    }

    static func parseOptionalClaudePID(_ raw: Any?) -> Int32? {
        guard let v = parseStrictInt(raw), v >= 1, v <= Int(Int32.max) else { return nil }
        return Int32(v)
    }

    /// 將通知內的 Unix `started` 時間戳換算為單調時鐘座標；
    /// 非有限、布林、早於 2020-01-01 或明顯超前本機牆鐘的無效值一律回 nil（忽略）。
    static func parseOptionalStartedMono(
        _ raw: Any?,
        nowMono: TimeInterval,
        wallNow: TimeInterval
    ) -> TimeInterval? {
        guard let startedUnix = parseStrictDouble(raw),
              startedUnix >= minStartedUnixSeconds,
              startedUnix <= wallNow + maxStartedFutureSkewSeconds else { return nil }
        let age = max(0, wallNow - startedUnix)
        return nowMono - age
    }

    private enum DoneParseResult {
        case omitted
        case valid(Int)
        case invalid
    }

    /// done：沒給或是布林 → .omitted（當沒給）；>= 0 整數 → .valid；其他無效值（負數、小數、溢位、字串等）→ .invalid（忽略整則）。
    private static func parseDoneField(_ raw: Any?) -> DoneParseResult {
        guard let raw else { return .omitted }
        if let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
            return .omitted
        }
        guard let v = parseStrictInt(raw), v >= 0 else { return .invalid }
        return .valid(v)
    }

    // MARK: 通知處理

    struct ProcessOutcome: Equatable {
        var didMutate: Bool
        var diagnosticLogMessage: String?
    }

    mutating func process(
        _ userInfo: [AnyHashable: Any],
        nowMono: TimeInterval,
        wallNow: TimeInterval = Date().timeIntervalSince1970
    ) -> ProcessOutcome {
        // 每秒最多 200 則（計入收到的所有訊息，含無效訊息），超過直接丟棄
        let sec = Int64(floor(nowMono))
        if rateWindowSecond != sec {
            rateWindowSecond = sec
            rateWindowCount = 0
        }
        guard rateWindowCount < Self.maxMessagesPerSecond else {
            return ProcessOutcome(didMutate: false, diagnosticLogMessage: nil)
        }
        rateWindowCount += 1

        pruneExpiredFinished(nowMono: nowMono)

        guard let cmd = userInfo["cmd"] as? String else {
            return recordInvalid(nowMono: nowMono)
        }
        guard let rawID = userInfo["id"] as? String,
              !rawID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              rawID.count <= Self.maxIDLength else {
            return recordInvalid(nowMono: nowMono)
        }
        let id = rawID

        let doneResult = Self.parseDoneField(userInfo["done"])
        if case .invalid = doneResult {
            return recordInvalid(nowMono: nowMono)
        }
        let parsedDone: Int?
        if case .valid(let v) = doneResult {
            parsedDone = v
        } else {
            parsedDone = nil
        }

        let rawLabel = userInfo["label"] as? String
        let parsedTotal = Self.parseOptionalTotal(userInfo["total"])
        let parsedEta = Self.parseOptionalEta(userInfo["eta"])
        let parsedClaudePID = Self.parseOptionalClaudePID(userInfo["claude_pid"])
        let parsedStartedMono = Self.parseOptionalStartedMono(userInfo["started"], nowMono: nowMono, wallNow: wallNow)
        let isHeartbeatFlag = Self.parseStrictBool(userInfo["heartbeat"]) == true

        var mutated = false

        switch cmd {
        case "start":
            if tasksByID[id] == nil && tasksByID.count >= Self.maxActiveTasks {
                break
            }
            removeFromFinished(id)
            let before = tasksByID[id]
            let clampedDone = parsedDone.map { d in parsedTotal.map { min(d, $0) } ?? d }
            let task = PetProgressTask(
                id: id,
                label: Self.sanitizeLabel(rawLabel, fallbackID: id),
                startedAtMono: parsedStartedMono ?? nowMono,
                lastSeenAtMono: nowMono,
                eta: parsedEta,
                total: parsedTotal,
                done: clampedDone,
                finishedAtMono: nil,
                claudePID: parsedClaudePID
            )
            upsertTask(task)
            if before.map({ !$0.hasSameDisplayFields(as: task) }) ?? true {
                mutated = true
            }

        case "update" where !isHeartbeatFlag:
            if isFinished(id, nowMono: nowMono) { break }
            if var existing = tasksByID[id] {
                if existing.isDone { break }
                let before = existing
                existing.lastSeenAtMono = nowMono
                if let rawLabel, !Self.cleanText(rawLabel).isEmpty {
                    existing.label = Self.sanitizeLabel(rawLabel, fallbackID: id)
                }
                if let parsedEta { existing.eta = parsedEta }
                if let parsedTotal { existing.total = parsedTotal }
                if let parsedClaudePID { existing.claudePID = parsedClaudePID }
                if existing.startedAtMono == nil, let parsedStartedMono {
                    existing.startedAtMono = parsedStartedMono
                }
                if let parsedDone {
                    existing.done = existing.total.map { min(parsedDone, $0) } ?? parsedDone
                } else if let currentDone = existing.done, let t = existing.total, currentDone > t {
                    existing.done = t
                }
                tasksByID[id] = existing
                if !existing.hasSameDisplayFields(as: before) {
                    mutated = true
                }
            } else {
                guard tasksByID.count < Self.maxActiveTasks else { break }
                let clampedDone = parsedDone.map { d in parsedTotal.map { min(d, $0) } ?? d }
                let task = PetProgressTask(
                    id: id,
                    label: Self.sanitizeLabel(rawLabel, fallbackID: id),
                    startedAtMono: parsedStartedMono ?? nowMono,
                    lastSeenAtMono: nowMono,
                    eta: parsedEta,
                    total: parsedTotal,
                    done: clampedDone,
                    finishedAtMono: nil,
                    claudePID: parsedClaudePID
                )
                upsertTask(task)
                mutated = true
            }

        case "heartbeat", "update":
            // heartbeat 或帶 heartbeat: true 的 update
            if isFinished(id, nowMono: nowMono) { break }
            if var existing = tasksByID[id] {
                if existing.isDone { break }
                let before = existing
                existing.lastSeenAtMono = nowMono
                if let rawLabel, !Self.cleanText(rawLabel).isEmpty {
                    existing.label = Self.sanitizeLabel(rawLabel, fallbackID: id)
                }
                if let parsedEta { existing.eta = parsedEta }
                if let parsedTotal { existing.total = parsedTotal }
                if let parsedClaudePID { existing.claudePID = parsedClaudePID }
                if existing.startedAtMono == nil, let parsedStartedMono {
                    existing.startedAtMono = parsedStartedMono
                }
                if let parsedDone {
                    existing.done = existing.total.map { min(parsedDone, $0) } ?? parsedDone
                } else if let currentDone = existing.done, let t = existing.total, currentDone > t {
                    existing.done = t
                }
                tasksByID[id] = existing
                if !existing.hasSameDisplayFields(as: before) {
                    mutated = true
                }
            } else if let parsedTotal {
                // 唯一允許心跳新建列的例外：不在已結束表且帶有效 total 的中途接手
                guard tasksByID.count < Self.maxActiveTasks else { break }
                let clampedDone = parsedDone.map { min($0, parsedTotal) }
                let task = PetProgressTask(
                    id: id,
                    label: Self.sanitizeLabel(rawLabel, fallbackID: id),
                    startedAtMono: parsedStartedMono,
                    lastSeenAtMono: nowMono,
                    eta: parsedEta,
                    total: parsedTotal,
                    done: clampedDone,
                    finishedAtMono: nil,
                    claudePID: parsedClaudePID
                )
                upsertTask(task)
                mutated = true
            }

        case "done":
            recordFinished(id, atMono: nowMono)
            if var existing = tasksByID[id] {
                if existing.finishedAtMono == nil {
                    existing.finishedAtMono = nowMono
                    existing.lastSeenAtMono = nowMono
                    if let total = existing.total, total >= 1 {
                        existing.done = total
                    }
                    tasksByID[id] = existing
                    mutated = true
                }
            }

        case "cancel":
            recordFinished(id, atMono: nowMono)
            if tasksByID[id] != nil {
                removeTask(id)
                mutated = true
            }

        default:
            return recordInvalid(nowMono: nowMono)
        }

        return ProcessOutcome(didMutate: mutated, diagnosticLogMessage: flushInvalidLogIfDue(nowMono: nowMono))
    }

    /// 執行打勾 3 秒移除、無消息逾時移除與已結束表過期清理。
    mutating func sweep(nowMono: TimeInterval) -> ProcessOutcome {
        pruneExpiredFinished(nowMono: nowMono)
        var toRemove: [String] = []
        for id in taskOrder {
            guard let task = tasksByID[id] else { continue }
            if let finishedAtMono = task.finishedAtMono {
                if nowMono - finishedAtMono >= Self.doneRemovalDelaySeconds {
                    toRemove.append(id)
                }
            } else {
                let etaDouble = (task.eta ?? 0) * 2.0
                let timeout = max(Self.minIdleTimeoutSeconds, etaDouble)
                if nowMono - task.lastSeenAtMono >= timeout {
                    // 沒消息逾時移除：不放進「已結束表」
                    toRemove.append(id)
                }
            }
        }
        for id in toRemove {
            removeTask(id)
        }
        return ProcessOutcome(didMutate: !toRemove.isEmpty, diagnosticLogMessage: flushInvalidLogIfDue(nowMono: nowMono))
    }

    // MARK: 內部輔助

    private mutating func upsertTask(_ task: PetProgressTask) {
        if tasksByID[task.id] == nil {
            taskOrder.append(task.id)
        }
        tasksByID[task.id] = task
    }

    private mutating func removeTask(_ id: String) {
        tasksByID.removeValue(forKey: id)
        if let idx = taskOrder.firstIndex(of: id) {
            taskOrder.remove(at: idx)
        }
    }

    private func isFinished(_ id: String, nowMono: TimeInterval) -> Bool {
        guard let ts = finishedAtMonoByID[id] else { return false }
        return (nowMono - ts) < Self.finishedRetentionSeconds
    }

    private mutating func recordFinished(_ id: String, atMono nowMono: TimeInterval) {
        pruneExpiredFinished(nowMono: nowMono)
        if let idx = finishedOrder.firstIndex(of: id) {
            finishedOrder.remove(at: idx)
        }
        finishedOrder.append(id)
        finishedAtMonoByID[id] = nowMono
        if finishedOrder.count > Self.maxFinishedEntries {
            let overflow = finishedOrder.count - Self.maxFinishedEntries
            for oldID in finishedOrder.prefix(overflow) {
                finishedAtMonoByID.removeValue(forKey: oldID)
            }
            finishedOrder.removeFirst(overflow)
        }
    }

    private mutating func removeFromFinished(_ id: String) {
        finishedAtMonoByID.removeValue(forKey: id)
        if let idx = finishedOrder.firstIndex(of: id) {
            finishedOrder.remove(at: idx)
        }
    }

    private mutating func pruneExpiredFinished(nowMono: TimeInterval) {
        guard !finishedOrder.isEmpty else { return }
        finishedOrder.removeAll { id in
            guard let ts = finishedAtMonoByID[id] else { return true }
            if (nowMono - ts) >= Self.finishedRetentionSeconds {
                finishedAtMonoByID.removeValue(forKey: id)
                return true
            }
            return false
        }
    }

    private mutating func recordInvalid(nowMono: TimeInterval) -> ProcessOutcome {
        invalidCountPending += 1
        return ProcessOutcome(didMutate: false, diagnosticLogMessage: flushInvalidLogIfDue(nowMono: nowMono))
    }

    private mutating func flushInvalidLogIfDue(nowMono: TimeInterval) -> String? {
        guard invalidCountPending > 0 else { return nil }
        if let last = lastInvalidLogAtMono, (nowMono - last) < Self.invalidLogIntervalSeconds {
            return nil
        }
        let count = invalidCountPending
        invalidCountPending = 0
        lastInvalidLogAtMono = nowMono
        return "略過 \(count) 則格式錯誤的 pet-progress 通知"
    }
}

/// 訂閱 pet-progress 通知並維護給 SwiftUI 顯示的長任務清單。
/// 僅在列集合或列內容實際變動（新增、更新、打勾、移除）時發布 `tasks`，不為時間流逝每秒觸發整頁重繪。
final class PetProgressMirror: ObservableObject {
    static let shared: PetProgressMirror = {
        let source: PetProgressNotificationSource = ClaudeTestRoots.unitRoot == nil
            ? DistributedPetProgressNotificationSource()
            : NoopPetProgressNotificationSource()
        return PetProgressMirror(
            notificationName: PetProgressStateMachine.resolvedNotificationName(),
            source: source,
            clock: SystemPetProgressClock(),
            logSink: { EventLog.log($0, $1) }
        )
    }()

    /// App 啟動入口：在非單元測試路徑下主動觸碰單例並建立通知訂閱，
    /// 避免啟動時右欄停在其他分頁而漏接僅發一次 `start` 的任務。
    @discardableResult
    static func startAtLaunch(
        isUnitTest: Bool = ClaudeTestRoots.unitRoot != nil,
        activate: () -> PetProgressMirror = { PetProgressMirror.shared }
    ) -> PetProgressMirror? {
        guard !isUnitTest else { return nil }
        return activate()
    }

    @Published private(set) var tasks: [PetProgressTask] = []

    let notificationName: String
    private let source: PetProgressNotificationSource
    private let clock: PetProgressClock
    private let logSink: (String, String) -> Void
    private let throttleInterval: TimeInterval
    private let timerInterval: TimeInterval

    private var machine = PetProgressStateMachine()
    private var subscriptionToken: AnyObject?
    private var timer: Timer?
    private var lastPublishAtMono: TimeInterval?
    private var pendingPublishWorkItem: DispatchWorkItem?

    /// 供單元測試檢查計時器是否處於停止狀態（沒有任何列時不應啟動計時器）。
    var isTimerRunning: Bool { timer != nil }

    /// 供測試確認是否已向通知來源建立訂閱。
    var isSubscribed: Bool { subscriptionToken != nil }

    /// 供單元測試查核內部最近心跳時間（不因僅更新 `lastSeenAtMono` 而發布 `tasks`）。
    func lastSeenAtMono(for id: String) -> TimeInterval? {
        machine.tasksByID[id]?.lastSeenAtMono
    }

    /// 以目前單調時鐘計算顯示快照。
    var displaySnapshots: [PetProgressDisplaySnapshot] {
        displaySnapshots(at: nil)
    }

    func displaySnapshots(at nowMono: TimeInterval? = nil) -> [PetProgressDisplaySnapshot] {
        let mono = nowMono ?? clock.monotonicSeconds()
        return tasks.map { PetProgressStateMachine.displaySnapshot(for: $0, nowMono: mono) }
    }

    /// 將 `TimelineView` 的排程刻點 `timelineDate` 換算為單調時鐘秒數：
    /// 僅套用 `timelineDate` 與本機牆鐘的微小排程偏移（夾在 ±1 秒內），確保系統牆鐘被前後調整時不影響已跑時間。
    func monotonicSeconds(forTimelineDate timelineDate: Date) -> TimeInterval {
        let mono = clock.monotonicSeconds()
        let drift = timelineDate.timeIntervalSince1970 - clock.wallSeconds()
        let clampedDrift = min(1.0, max(-1.0, drift.isFinite ? drift : 0))
        return mono + clampedDrift
    }

    init(
        notificationName: String = PetProgressStateMachine.resolvedNotificationName(),
        source: PetProgressNotificationSource = DistributedPetProgressNotificationSource(),
        clock: PetProgressClock = SystemPetProgressClock(),
        throttleInterval: TimeInterval = 1.0,
        timerInterval: TimeInterval = 1.0,
        logSink: @escaping (String, String) -> Void = { EventLog.log($0, $1) }
    ) {
        self.notificationName = notificationName
        self.source = source
        self.clock = clock
        self.throttleInterval = max(0, throttleInterval)
        self.timerInterval = max(0.05, timerInterval)
        self.logSink = logSink

        self.subscriptionToken = source.subscribe(name: notificationName) { [weak self] userInfo in
            self?.receiveNotification(userInfo)
        }
    }

    deinit {
        pendingPublishWorkItem?.cancel()
        timer?.invalidate()
        if let token = subscriptionToken {
            source.unsubscribe(token)
        }
    }

    /// 通知回呼入口：一律切回主執行緒再改狀態。
    private func receiveNotification(_ userInfo: [AnyHashable: Any]) {
        if Thread.isMainThread {
            handleNotificationOnMain(userInfo)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.handleNotificationOnMain(userInfo)
            }
        }
    }

    /// 供主執行緒直接餵入通知（含單測同步驗證）。
    func handleNotificationOnMain(_ userInfo: [AnyHashable: Any]) {
        let nowMono = clock.monotonicSeconds()
        let wallNow = clock.wallSeconds()
        let outcome = machine.process(userInfo, nowMono: nowMono, wallNow: wallNow)
        if let msg = outcome.diagnosticLogMessage {
            logSink("長任務", msg)
        }
        updateTimerState()
        if outcome.didMutate {
            schedulePublish(nowMono: nowMono)
        }
    }

    /// 執行一次逾時與打勾 3 秒清理（由內部計時器定期呼叫，亦可由單測以假時鐘手動驅動）。
    /// 僅在實際移除列時才發布，不為單純的時間流逝觸發 `objectWillChange`。
    func sweepNow() {
        let nowMono = clock.monotonicSeconds()
        let outcome = machine.sweep(nowMono: nowMono)
        if let msg = outcome.diagnosticLogMessage {
            logSink("長任務", msg)
        }
        updateTimerState()
        if outcome.didMutate {
            schedulePublish(nowMono: nowMono)
        }
    }

    /// 立刻把暫緩的節流重繪送出（供測試確認合併後的最終快照）。
    func flushPendingPublish() {
        guard pendingPublishWorkItem != nil else { return }
        publishNow(nowMono: clock.monotonicSeconds())
    }

    private func schedulePublish(nowMono: TimeInterval) {
        if throttleInterval <= 0 {
            publishNow(nowMono: nowMono)
            return
        }
        if let last = lastPublishAtMono {
            let elapsed = nowMono - last
            if elapsed >= 0 && elapsed < throttleInterval {
                guard pendingPublishWorkItem == nil else { return }
                let delay = max(0.01, throttleInterval - elapsed)
                let item = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.pendingPublishWorkItem = nil
                    self.publishNow(nowMono: self.clock.monotonicSeconds())
                }
                pendingPublishWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
                return
            }
        }
        publishNow(nowMono: nowMono)
    }

    private func publishNow(nowMono: TimeInterval) {
        pendingPublishWorkItem?.cancel()
        pendingPublishWorkItem = nil
        lastPublishAtMono = nowMono
        let nextTasks = machine.tasks
        if !PetProgressTask.hasSameDisplayTasks(nextTasks, tasks) {
            tasks = nextTasks
        }
    }

    private func updateTimerState() {
        if machine.activeCount == 0 {
            timer?.invalidate()
            timer = nil
        } else if timer == nil {
            let t = Timer(timeInterval: timerInterval, repeats: true) { [weak self] _ in
                self?.sweepNow()
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }
}

/// 右欄「正在跑」下方的獨立「長任務」區（顯示留在長任務區的 pet-progress 鏡像列）。
/// 由區塊內自己的 `TimelineView` 每秒刷新已跑時間，避免父視圖每秒整頁重算。
struct PetProgressSectionView: View {
    @Environment(\.uiScale) private var s
    @ObservedObject var mirror: PetProgressMirror
    /// 已分流後留在「長任務」區的列；未提供時直接列出 `mirror.tasks`（無前綴）。
    var sectionItems: [PetProgressSectionItem]? = nil
    var topPadding: CGFloat = 0

    private var resolvedItems: [PetProgressSectionItem] {
        sectionItems ?? mirror.tasks.map {
            PetProgressSectionItem(task: $0, ownerConversationID: nil, ownerChatTitle: nil)
        }
    }

    var body: some View {
        let items = resolvedItems
        if !items.isEmpty {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let nowMono = mirror.monotonicSeconds(forTimelineDate: ctx.date)
                let snapshots = items.map { item in
                    PetProgressStateMachine.displaySnapshot(
                        for: item.task,
                        nowMono: nowMono,
                        ownerChatTitle: item.ownerChatTitle
                    )
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(L("長任務"))
                        .font(InterfaceFont.swiftUIFont(size: 12 * s))
                        .padding(.top, 4)
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(snapshots) { snap in
                            row(snap)
                        }
                    }
                    .font(InterfaceFont.swiftUIFont(size: 10.5 * s, design: .monospaced))
                }
                .padding(.top, topPadding)
            }
        }
    }

    @ViewBuilder
    private func row(_ snap: PetProgressDisplaySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 2.5) {
            HStack(alignment: .center, spacing: 4) {
                if snap.isDone {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10 * s))
                        .foregroundStyle(.green)
                }
                Text(snap.label)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(snap.label)
                    .layoutPriority(1)
                Spacer(minLength: 4)
                Text(snap.statusText)
                    .font(InterfaceFont.swiftUIFont(size: 9.5 * s, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(snap.isOverdue ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            if let ratio = snap.ratio {
                PetProgressBarView(ratio: ratio, isOverdue: snap.isOverdue, scale: s)
            }
        }
        .accessibilityIdentifier("petProgressRow-\(snap.id)")
    }
}

struct PetProgressBarView: View {
    let ratio: Double
    let isOverdue: Bool
    var scale: CGFloat = 1

    private var fillColor: Color { isOverdue ? .orange : .green }
    private var trackColor: Color { Color.primary.opacity(0.16) }

    var body: some View {
        let clamped = min(1.0, max(0.0, ratio.isFinite ? ratio : 0))
        let barHeight = max(4, 4.5 * scale)
        GeometryReader { g in
            let w = max(0, g.size.width)
            let fillW = w * CGFloat(clamped)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(trackColor)
                    .frame(width: w, height: barHeight)
                Capsule()
                    .fill(fillColor)
                    .frame(width: fillW, height: barHeight)
                    .opacity(fillW > 0 ? 1 : 0)
            }
            .frame(width: w, height: barHeight, alignment: .leading)
        }
        .frame(height: barHeight)
    }
}
