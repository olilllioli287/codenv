import SwiftUI
import AppKit
import Combine

/// Claude 多帳號用量顯示的純函式格式化工具（本地日期時間與時區、剩餘比例方向、官方頁面連結）。
enum ClaudeAccountUsageFormatting {
    static let officialUsageURL = URL(string: "https://claude.ai/settings/usage")!

    static func openOfficialUsagePage() {
        NSWorkspace.shared.open(officialUsageURL)
    }

    static func windowLabel(_ rawName: String) -> String {
        if rawName == "session" { return L("5 小時") }
        if rawName == "week (all models)" { return L("每週") }
        if rawName.hasPrefix("week ("), rawName.hasSuffix(")") {
            let start = rawName.index(rawName.startIndex, offsetBy: 6)
            let end = rawName.index(before: rawName.endIndex)
            let model = String(rawName[start..<end])
            if !model.isEmpty { return L("\(model) 每週") }
        }
        return rawName
    }

    static func clampedPercent(_ value: Int) -> Int {
        max(0, min(100, value))
    }

    static func remainingPercent(fromUsedPercent usedPercent: Int) -> Int {
        100 - clampedPercent(usedPercent)
    }

    static func remainingPercentText(fromUsedPercent usedPercent: Int) -> String {
        "\(remainingPercent(fromUsedPercent: usedPercent))%"
    }

    static func remainingBarFraction(fromUsedPercent usedPercent: Int) -> CGFloat {
        CGFloat(remainingPercent(fromUsedPercent: usedPercent)) / 100
    }

    /// 剩餘比例 <= 20% 轉紅，其餘綠，與既有 UsageRowView 警戒門檻一致；過期淡化時改次要色。
    static func remainingBarColor(_ remainingPercent: Int, dimmed: Bool) -> Color {
        if dimmed { return .secondary }
        return clampedPercent(remainingPercent) <= 20 ? .red : .green
    }

    static func localTimeZoneLabel(for date: Date, timeZone: TimeZone = .current) -> String {
        let id = timeZone.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if !id.isEmpty { return id }
        return timeZone.abbreviation(for: date) ?? "UTC"
    }

    static func localDateTimeWithTimeZone(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy/MM/dd HH:mm"
        return "\(formatter.string(from: date)) (\(localTimeZoneLabel(for: date, timeZone: timeZone)))"
    }

    struct ResetDisplay: Equatable {
        let text: String
        let isExpired: Bool
        let isUnknown: Bool
    }

    static func resetDisplay(
        for window: ClaudeUsageWindow,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> ResetDisplay {
        if window.isIdle { return ResetDisplay(text: L("尚未開始"), isExpired: false, isUnknown: true) }
        guard let resetAt = window.resetAt, UsageMonitor.validResetDate(resetAt) != nil else {
            return ResetDisplay(text: L("重置時間：未知"), isExpired: false, isUnknown: true)
        }
        let formatted = localDateTimeWithTimeZone(resetAt, timeZone: timeZone)
        if resetAt <= now {
            return ResetDisplay(text: L("已重置，待更新（\(formatted)）"), isExpired: true, isUnknown: false)
        }
        return ResetDisplay(text: L("重置：\(formatted)"), isExpired: false, isUnknown: false)
    }

    struct WindowRowStyle: Equatable {
        let remainingPercent: Int
        let percentText: String
        let barFraction: CGFloat
        let resetInfo: ResetDisplay
        let effectiveDimmed: Bool
        let barColor: Color
    }

    static func windowRowStyle(
        for window: ClaudeUsageWindow,
        dimmed: Bool,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> WindowRowStyle {
        let remaining = remainingPercent(fromUsedPercent: window.usedPercent)
        let resetInfo = resetDisplay(for: window, now: now, timeZone: timeZone)
        let effectiveDimmed = dimmed || resetInfo.isExpired
        // 過了重置點的舊百分比、沒在計時的 5 小時窗都不是現在的剩餘，跟其他卡片一樣寫「—」
        let hidesPercent = resetInfo.isExpired || window.isIdle
        let barColor = remainingBarColor(remaining, dimmed: effectiveDimmed || window.isIdle)
        return WindowRowStyle(
            remainingPercent: remaining,
            percentText: hidesPercent ? "—" : remainingPercentText(fromUsedPercent: window.usedPercent),
            barFraction: hidesPercent ? 0 : remainingBarFraction(fromUsedPercent: window.usedPercent),
            resetInfo: resetInfo,
            effectiveDimmed: effectiveDimmed,
            barColor: barColor
        )
    }

    struct CardDisplayState: Equatable {
        /// 上次成功讀數本身已過舊（滿 300 秒或任一窗口跨過重置點）
        let isExpiredWithData: Bool
        /// 標題列是否顯示「已過期」徽章
        let showExpiredBadge: Bool
        /// 卡片標題與窗口列是否淡化
        let isDimmed: Bool
        /// 更新失敗時的提示文案（無錯誤為 nil）
        let errorText: String?
        /// 底部「讀取於 …」文字（僅在資料本身過舊時附「資料已過期」）
        let readAtText: String
    }

    static func readAtText(
        _ date: Date?,
        isDataExpired: Bool,
        timeZone: TimeZone = .current
    ) -> String {
        guard let date else { return L("讀取時間：未知") }
        let formatted = localDateTimeWithTimeZone(date, timeZone: timeZone)
        return isDataExpired ? L("讀取於 \(formatted)（資料已過期）") : L("讀取於 \(formatted)")
    }

    static func errorNoticeText(
        _ error: String,
        hasCachedWindows: Bool,
        isDataExpired: Bool,
        compact: Bool
    ) -> String {
        guard hasCachedWindows else { return LV(error) }
        if isDataExpired {
            return compact ? L("更新失敗（顯示舊資料）") : L("更新失敗（顯示上次讀取的舊資料）")
        }
        return L("更新失敗（顯示上次資料）")
    }

    static func cardDisplayState(
        for snapshot: ClaudeUsageSnapshot,
        isSignedIn: Bool,
        timeZone: TimeZone = .current,
        compact: Bool = false
    ) -> CardDisplayState {
        let hasWindows = !snapshot.windows.isEmpty
        let isExpiredWithData = isSignedIn && snapshot.isDataExpired && snapshot.readAt != nil
        let isDimmed = !isSignedIn || (isExpiredWithData && !snapshot.isLoading)
        let errorText = snapshot.error.map {
            errorNoticeText($0, hasCachedWindows: hasWindows, isDataExpired: snapshot.isDataExpired, compact: compact)
        }
        let readText = readAtText(snapshot.readAt, isDataExpired: snapshot.isDataExpired, timeZone: timeZone)
        return CardDisplayState(
            isExpiredWithData: isExpiredWithData,
            showExpiredBadge: isExpiredWithData,
            isDimmed: isDimmed,
            errorText: errorText,
            readAtText: readText
        )
    }

    static func statusColor(_ status: String) -> Color {
        switch status {
        case "已登入": return .green
        case "登入中": return .accentColor
        case "未登入": return .orange
        case "已停用": return .red
        default: return .secondary
        }
    }
}

/// 側欄（UsagePanel）按目前分頁去重後的 Claude 帳號清單與各帳號使用中的模型／聊天室。
enum ClaudeAccountPanelResolver {
    struct PanelAccountEntry: Identifiable {
        let accountID: UUID?
        var models: [(model: String, titles: [String])]

        var id: String { accountID?.uuidString ?? "default" }
    }

    static func accountsInCurrentWindow(store: Store) -> [PanelAccountEntry] {
        var entries: [PanelAccountEntry] = []

        func append(accountID: UUID?, model: String, title: String) {
            if let idx = entries.firstIndex(where: { $0.accountID == accountID }) {
                if let mIdx = entries[idx].models.firstIndex(where: { $0.model == model }) {
                    entries[idx].models[mIdx].titles.append(title)
                } else {
                    entries[idx].models.append((model, [title]))
                }
            } else {
                entries.append(PanelAccountEntry(accountID: accountID, models: [(model, [title])]))
            }
        }

        for id in store.currentWindow?.root?.leaves ?? [] {
            guard let c = store.conversation(id), !c.isBrowser,
                  UsagePool.of(model: c.terminal == true ? nil : c.model) == .cc else { continue }
            append(accountID: c.claudeAccountID, model: store.displayModel(id), title: c.title)
        }

        // 本機模型背景壓縮（呼叫 Haiku）歸入預設帳號
        for id in store.currentWindow?.root?.leaves ?? [] {
            guard let bgModel = store.backgroundModel[id], let c = store.conversation(id) else { continue }
            append(accountID: nil, model: bgModel, title: c.title)
        }

        if entries.isEmpty {
            return [PanelAccountEntry(accountID: nil, models: [])]
        }
        return entries
    }

    static func extraAccountIDsInCurrentWindow(store: Store) -> [UUID] {
        accountsInCurrentWindow(store: store).compactMap(\.accountID)
    }
}

/// 供 UsageFullPage 訂閱 ClaudeAccountManager.rows 的輕量橋接（測試環境無 AppDelegate 時安全回傳空陣列）。
final class ClaudeAccountRowsObserver: ObservableObject {
    @Published private(set) var rows: [ClaudeAccountManager.Row] = []
    private var cancellable: AnyCancellable?
    private weak var bound: ClaudeAccountManager?

    init(manager: ClaudeAccountManager? = nil) {
        let resolved = manager ?? (NSApp?.delegate as? AppDelegate)?.store?.claudeAccountManager
        bind(resolved)
    }

    func bind(_ manager: ClaudeAccountManager?) {
        guard bound !== manager else { return }
        bound = manager
        cancellable = nil
        guard let manager else {
            rows = []
            return
        }
        rows = manager.rows
        cancellable = manager.$rows.sink { [weak self] next in
            self?.rows = next
        }
    }
}

struct ClaudeAccountUsageCardRenderState: Equatable {
    let accountID: UUID
    let display: ClaudeAccountUsageFormatting.CardDisplayState
    let windowBarColors: [Color]
    let windowResetDisplays: [ClaudeAccountUsageFormatting.ResetDisplay]
}

struct ClaudeAccountUsageCardRenderPreferenceKey: PreferenceKey {
    static var defaultValue: [UUID: ClaudeAccountUsageCardRenderState] = [:]
    static func reduce(
        value: inout [UUID: ClaudeAccountUsageCardRenderState],
        nextValue: () -> [UUID: ClaudeAccountUsageCardRenderState]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// 單一 Claude 額外帳號窗口列：顯示剩餘比例、剩餘進度條與本地重置日期時間及時區。
struct ClaudeAccountWindowRowView: View {
    @Environment(\.uiScale) private var s
    let window: ClaudeUsageWindow
    var dimmed: Bool = false
    var compact: Bool = false
    var now: Date = Date()

    var body: some View {
        let style = ClaudeAccountUsageFormatting.windowRowStyle(for: window, dimmed: dimmed, now: now)
        let resetInfo = style.resetInfo
        let effectiveDimmed = style.effectiveDimmed
        let barColor = style.barColor
        let percentText = style.percentText
        let barFraction = style.barFraction
        let label = ClaudeAccountUsageFormatting.windowLabel(window.name)
        let tooltip: String = {
            if let sourceTZ = window.sourceTimeZone, !sourceTZ.isEmpty {
                return L("來源時區：\(sourceTZ)")
            }
            return ""
        }()

        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 6) {
                if let gl = UsagePool.cc.glyph {
                    Image(nsImage: gl.image).resizable().renderingMode(gl.template ? .template : .original)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: (compact ? 12 : 13) * s, height: (compact ? 12 : 13) * s)
                        .foregroundStyle(.secondary)
                }
                Text(label)
                    .font(InterfaceFont.swiftUIFont(size: (compact ? 11.5 : 12) * s))
                    .foregroundStyle(effectiveDimmed ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Text(percentText)
                    .font(InterfaceFont.swiftUIFont(size: (compact ? 12.5 : 14) * s, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(barColor)
                    .fixedSize()
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    Capsule().fill(barColor)
                        .frame(width: g.size.width * barFraction)
                }
            }
            .frame(height: 5)
            Text(resetInfo.text)
                .font(InterfaceFont.swiftUIFont(size: (compact ? 10.5 : 11) * s))
                .foregroundStyle((effectiveDimmed || resetInfo.isUnknown) ? AnyShapeStyle(.secondary) : AnyShapeStyle(UsageHighlightColor.color))
                .fixedSize(horizontal: false, vertical: true)
        }
        .opacity(effectiveDimmed ? 0.72 : 1.0)
        .help(tooltip)
    }
}

/// 完整用量頁（UsageFullPage）的額外 Claude 帳號獨立卡片，每帳號一卡、不合計百分比。
struct ClaudeExtraAccountUsageCard: View {
    @Environment(\.uiScale) private var s
    let row: ClaudeAccountManager.Row
    @ObservedObject var usage: ClaudeAccountUsage = .shared

    var body: some View {
        let now = UsageMonitor.effectiveNow(base: usage.currentDate)
        let isSignedIn = (row.status == "已登入")
        let snapshot = usage.snapshot(for: row.id, at: now)
        let hasWindows = !snapshot.windows.isEmpty
        let display = ClaudeAccountUsageFormatting.cardDisplayState(for: snapshot, isSignedIn: isSignedIn, compact: false)
        let isDimmed = display.isDimmed

        let windowStyles = snapshot.windows.map {
            ClaudeAccountUsageFormatting.windowRowStyle(for: $0, dimmed: display.isExpiredWithData, now: now)
        }
        let renderState = ClaudeAccountUsageCardRenderState(
            accountID: row.id,
            display: display,
            windowBarColors: windowStyles.map(\.barColor),
            windowResetDisplays: windowStyles.map(\.resetInfo)
        )

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                if let gl = UsagePool.cc.glyph {
                    Image(nsImage: gl.image).resizable().renderingMode(gl.template ? .template : .original)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 15 * s, height: 15 * s)
                        .opacity(isDimmed ? 0.5 : 1.0)
                }
                Text(row.name)
                    .font(InterfaceFont.swiftUIFont(size: 13 * s, weight: .semibold))
                    .foregroundStyle(isDimmed ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(L("Claude"))
                    .font(InterfaceFont.swiftUIFont(size: 9.5 * s, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5 * s).padding(.vertical, 2 * s)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
                    .fixedSize()
                if !isSignedIn {
                    accountStatusBadge(LV(row.status), color: ClaudeAccountUsageFormatting.statusColor(row.status))
                } else if display.showExpiredBadge {
                    accountStatusBadge(L("已過期"), color: .orange)
                }
                Spacer(minLength: 4)
                if snapshot.isLoading {
                    ProgressView().controlSize(.mini)
                } else {
                    Button(action: { usage.refresh(row.id, manual: true) }) {
                        Image(systemName: "arrow.clockwise").font(.system(size: 11 * s))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(!isSignedIn)
                    .opacity(isSignedIn ? 1.0 : 0.35)
                    .help(isSignedIn
                          ? L("重新查詢此帳號用量（手動刷新間隔 30 秒）")
                          : L("帳號尚未完成登入，無法查詢用量"))
                }
            }

            if !isSignedIn {
                VStack(alignment: .leading, spacing: 5 * s) {
                    Text(LV(row.blockedReason ?? L("請先於設定中完成登入")))
                        .font(InterfaceFont.swiftUIFont(size: 11 * s))
                        .foregroundStyle(row.status == "已停用" ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                if hasWindows {
                    ForEach(snapshot.windows, id: \.name) { window in
                        ClaudeAccountWindowRowView(window: window, dimmed: display.isExpiredWithData, now: now)
                    }
                }

                if let errorText = display.errorText {
                    unavailableSection(message: errorText, compact: false)
                } else if !hasWindows {
                    Text(snapshot.isLoading ? L("查詢中…") : L("尚未取得用量資料"))
                        .font(InterfaceFont.swiftUIFont(size: 11.5 * s))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(display.readAtText)
                    .font(InterfaceFont.swiftUIFont(size: 10 * s))
                    .foregroundStyle(display.isExpiredWithData ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.tertiary))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12 * s)
        .frame(width: UsageFullPage.cardWidth * s, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.05)))
        .preference(key: ClaudeAccountUsageCardRenderPreferenceKey.self, value: [row.id: renderState])
    }

    private func accountStatusBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(InterfaceFont.swiftUIFont(size: 9.5 * s, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 5 * s).padding(.vertical, 2 * s)
            .background(Capsule().fill(color.opacity(0.14)))
            .fixedSize()
    }

    private func unavailableSection(message: String, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6 * s) {
            HStack(alignment: .top, spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: (compact ? 10 : 11) * s))
                    .foregroundStyle(.orange)
                    .padding(.top, 1)
                Text(message)
                    .font(InterfaceFont.swiftUIFont(size: (compact ? 10.5 : 11) * s))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(action: { ClaudeAccountUsageFormatting.openOfficialUsagePage() }) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: (compact ? 9.5 : 10) * s))
                    Text(L("開啟官方用量頁"))
                        .font(InterfaceFont.swiftUIFont(size: (compact ? 10 : 10.5) * s))
                }
                .padding(.horizontal, 8 * s).padding(.vertical, 2.5 * s)
                .overlay(Capsule().stroke(Color.primary.opacity(0.3), lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(L("在瀏覽器開啟 claude.ai 官方用量頁查詢"))
        }
    }
}

/// 右側用量面板（UsagePanel）的 Claude Code 區塊：無額外帳號時維持原樣，有額外帳號時按分頁同帳號去重逐一呈現。
struct UsagePanelClaudeSection: View {
    @Environment(\.uiScale) private var s
    @ObservedObject var m: UsageMonitor
    @ObservedObject var store: Store
    @ObservedObject var accountManager: ClaudeAccountManager
    @ObservedObject var accountUsage: ClaudeAccountUsage = .shared

    var body: some View {
        let entries = ClaudeAccountPanelResolver.accountsInCurrentWindow(store: store)
        let hasNonDefaultInTab = entries.contains { $0.accountID != nil }

        if !hasNonDefaultInTab {
            // 沒有額外帳號（或目前分頁只使用預設帳號）：與改動前完全一致
            defaultClaudeBlock(models: store.modelsInCurrentWindow(.cc), showHeader: false)
        } else {
            let now = UsageMonitor.effectiveNow(base: accountUsage.currentDate)
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                if index > 0 {
                    Divider().opacity(0.25)
                }
                if let accountID = entry.accountID {
                    extraAccountBlock(accountID: accountID, models: entry.models, now: now)
                } else {
                    defaultClaudeBlock(models: entry.models, showHeader: true)
                }
            }
        }
    }

    @ViewBuilder
    private func defaultClaudeBlock(models: [(model: String, titles: [String])], showHeader: Bool) -> some View {
        let rowFreshness = m.claudeFreshness()
        if showHeader {
            HStack(spacing: 5) {
                Text(L("預設"))
                    .font(InterfaceFont.swiftUIFont(size: 11.5 * s, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(L("Claude"))
                    .font(InterfaceFont.swiftUIFont(size: 9.5 * s, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5 * s).padding(.vertical, 1.5 * s)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
                Spacer(minLength: 4)
                if case .stale(let mins) = rowFreshness {
                    Text(UsageFreshness.ageLabel(minutes: mins))
                        .font(InterfaceFont.swiftUIFont(size: 10 * s))
                        .foregroundStyle(.tertiary)
                }
            }
        } else if case .stale(let mins) = rowFreshness {
            Text(UsageFreshness.ageLabel(minutes: mins))
                .font(InterfaceFont.swiftUIFont(size: 10 * s))
                .foregroundStyle(.tertiary)
        }
        ForEach(m.rows(.cc)) { r in UsageRowView(row: r, freshness: rowFreshness) }
        ActiveUsageModelsView(models: models)
        PoolNote(m: m, pool: .cc)
    }

    @ViewBuilder
    private func extraAccountBlock(
        accountID: UUID,
        models: [(model: String, titles: [String])],
        now: Date
    ) -> some View {
        let row = accountManager.rows.first { $0.id == accountID }
        let isSignedIn = (row?.status == "已登入")
        let snapshot = accountUsage.snapshot(for: accountID, at: now)
        let hasWindows = !snapshot.windows.isEmpty
        let display = ClaudeAccountUsageFormatting.cardDisplayState(for: snapshot, isSignedIn: isSignedIn, compact: true)
        let isDimmed = display.isDimmed

        let windowStyles = snapshot.windows.map {
            ClaudeAccountUsageFormatting.windowRowStyle(for: $0, dimmed: display.isExpiredWithData, now: now)
        }
        let renderState = ClaudeAccountUsageCardRenderState(
            accountID: accountID,
            display: display,
            windowBarColors: windowStyles.map(\.barColor),
            windowResetDisplays: windowStyles.map(\.resetInfo)
        )

        VStack(alignment: .leading, spacing: 6 * s) {
            HStack(spacing: 5) {
                Text(row?.name ?? L("未知帳號"))
                    .font(InterfaceFont.swiftUIFont(size: 11.5 * s, weight: .semibold))
                    .foregroundStyle(isDimmed ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let row {
                    if !isSignedIn {
                        let color = ClaudeAccountUsageFormatting.statusColor(row.status)
                        Text(LV(row.status))
                            .font(InterfaceFont.swiftUIFont(size: 9.5 * s, weight: .medium))
                            .foregroundStyle(color)
                            .padding(.horizontal, 5 * s).padding(.vertical, 1.5 * s)
                            .background(Capsule().fill(color.opacity(0.14)))
                            .fixedSize()
                    } else if display.showExpiredBadge {
                        Text(L("已過期"))
                            .font(InterfaceFont.swiftUIFont(size: 9.5 * s, weight: .medium))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5 * s).padding(.vertical, 1.5 * s)
                            .background(Capsule().fill(Color.orange.opacity(0.14)))
                            .fixedSize()
                    }
                } else {
                    Text(L("已移除"))
                        .font(InterfaceFont.swiftUIFont(size: 9.5 * s, weight: .medium))
                        .foregroundStyle(.red)
                        .padding(.horizontal, 5 * s).padding(.vertical, 1.5 * s)
                        .background(Capsule().fill(Color.red.opacity(0.14)))
                        .fixedSize()
                }
                Spacer(minLength: 4)
                if snapshot.isLoading {
                    ProgressView().controlSize(.mini)
                } else if isSignedIn {
                    Button(action: { accountUsage.refresh(accountID, manual: true) }) {
                        Image(systemName: "arrow.clockwise").font(.system(size: 10 * s))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
                    .help(L("重新查詢此帳號用量（手動刷新間隔 30 秒）"))
                }
            }

            if let row {
                if !isSignedIn {
                    Text(LV(row.blockedReason ?? L("請先於設定中完成登入")))
                        .font(InterfaceFont.swiftUIFont(size: 10.5 * s))
                        .foregroundStyle(row.status == "已停用" ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    if hasWindows {
                        ForEach(snapshot.windows, id: \.name) { window in
                            ClaudeAccountWindowRowView(window: window, dimmed: display.isExpiredWithData, compact: true, now: now)
                        }
                    }
                    if let errorText = display.errorText {
                        VStack(alignment: .leading, spacing: 4 * s) {
                            Text(errorText)
                                .font(InterfaceFont.swiftUIFont(size: 10.5 * s))
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                            Button(action: { ClaudeAccountUsageFormatting.openOfficialUsagePage() }) {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.up.right.square").font(.system(size: 9.5 * s))
                                    Text(L("開啟官方用量頁")).font(InterfaceFont.swiftUIFont(size: 10 * s))
                                }
                                .padding(.horizontal, 7 * s).padding(.vertical, 2 * s)
                                .overlay(Capsule().stroke(Color.primary.opacity(0.3), lineWidth: 1))
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                        }
                    } else if !hasWindows {
                        Text(snapshot.isLoading ? L("查詢中…") : L("尚未取得用量資料"))
                            .font(InterfaceFont.swiftUIFont(size: 10.5 * s))
                            .foregroundStyle(.tertiary)
                    }
                    if snapshot.readAt != nil || snapshot.error != nil {
                        Text(display.readAtText)
                            .font(InterfaceFont.swiftUIFont(size: 9.5 * s))
                            .foregroundStyle(display.isExpiredWithData ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.tertiary))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                Text(L("帳號未登記或已移除"))
                    .font(InterfaceFont.swiftUIFont(size: 10.5 * s))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ActiveUsageModelsView(models: models)
        }
        .onAppear {
            if isSignedIn {
                accountUsage.refresh(accountID)
            }
        }
        .preference(key: ClaudeAccountUsageCardRenderPreferenceKey.self, value: [accountID: renderState])
    }
}
