import SwiftUI

/// 「收工」膠囊與待續清單的純呈現邏輯（與 SwiftUI 視圖分離，方便單元測試驗證）。
enum ShutdownCapsulePresentation {
    static let presetMinutes: [Int] = [5, 10, 15, 30, 60]
    static let minMinutes = 1
    static let maxMinutes = 240

    struct StatusBucketKey: Hashable {
        let status: ShutdownStatus
        let backgroundUnverified: Bool
    }

    struct StatusCount: Identifiable, Equatable {
        let status: ShutdownStatus
        let backgroundUnverified: Bool
        let count: Int

        init(status: ShutdownStatus, backgroundUnverified: Bool = false, count: Int) {
            self.status = status
            self.backgroundUnverified = backgroundUnverified
            self.count = count
        }

        var id: String {
            backgroundUnverified ? "\(status.rawValue)-unverified" : status.rawValue
        }

        var label: String {
            ShutdownCapsulePresentation.statusLabel(status, backgroundUnverified: backgroundUnverified)
        }
    }

    static let statusSummaryOrder: [ShutdownStatus] = [
        .working,
        .queued,
        .backgroundPending,
        .awaitingApproval,
        .held,
        .addedDuringShutdown,
        .notStopped,
        .interrupted,
        .stopped,
        .idleBeforeSend,
        .skipped,
        .offline,
        .archived,
    ]

    /// 倒數顯示：滿 1 分顯示 mm:ss，不到 1 分顯示秒。
    static func formatRemaining(_ remaining: TimeInterval?) -> String {
        let clamped = max(0, remaining ?? 0)
        let totalSeconds = Int(ceil(clamped))
        if totalSeconds < 60 {
            return L("\(totalSeconds)秒")
        }
        let mins = totalSeconds / 60
        let secs = totalSeconds % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    static func pillLabel(phase: ShutdownPhase, remaining: TimeInterval?, startPending: Bool = false) -> String {
        if phase == .idle && startPending {
            return L("正在啟動收工…")
        }
        switch phase {
        case .idle:
            return L("收工")
        case .counting:
            return formatRemaining(remaining)
        case .finished:
            return L("已收工")
        }
    }

    /// 驗證自訂輸入：僅接受 1～240 的正整數分鐘。
    static func parseCustomMinutes(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let value = Int(trimmed),
              (minMinutes...maxMinutes).contains(value) else {
            return nil
        }
        return value
    }

    /// 目前僅 Claude 引擎具備背景任務追蹤能力；其餘引擎轉閒置時須標示未確認背景程序。
    static func supportsBackgroundTaskTracking(engine: String) -> Bool {
        engine.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "claude"
    }

    static func isBackgroundUnverified(status: ShutdownStatus, engine: String) -> Bool {
        status == .stopped && !supportsBackgroundTaskTracking(engine: engine)
    }

    static func engineDisplayName(_ engine: String) -> String {
        switch engine.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "agy": return "agy"
        case "copilot": return "Copilot"
        case "local": return L("本機模型")
        case "apple": return "Apple"
        case "": return L("未知")
        default: return engine
        }
    }

    static func statusLabel(_ status: ShutdownStatus, backgroundUnverified: Bool = false) -> String {
        switch status {
        case .queued:
            return L("已排隊未確認")
        case .working:
            return L("仍在工作")
        case .backgroundPending:
            return L("背景任務未結束")
        case .awaitingApproval:
            return L("等待核准")
        case .held:
            return L("被保留")
        case .stopped:
            return backgroundUnverified ? L("已轉閒置（未確認背景程序）") : L("已停")
        case .notStopped:
            return L("期限到未收好")
        case .addedDuringShutdown:
            return L("收工期間新增")
        case .idleBeforeSend:
            return L("送前已閒置")
        case .interrupted:
            return L("中斷待查")
        case .skipped:
            return L("已略過")
        case .archived:
            return L("已封存")
        case .offline:
            return L("離線")
        }
    }

    static func statusLabel(_ status: ShutdownStatus, engine: String?) -> String {
        let unverified = engine.map { isBackgroundUnverified(status: status, engine: $0) } ?? false
        return statusLabel(status, backgroundUnverified: unverified)
    }

    static func statusLabel(for entry: ShutdownEntry) -> String {
        statusLabel(entry.status, engine: entry.engine)
    }

    static func statusCounts(from entries: [ShutdownEntry]) -> [StatusCount] {
        var bucket: [StatusBucketKey: Int] = [:]
        for entry in entries {
            let key = StatusBucketKey(
                status: entry.status,
                backgroundUnverified: isBackgroundUnverified(status: entry.status, engine: entry.engine)
            )
            bucket[key, default: 0] += 1
        }
        var result: [StatusCount] = []
        for status in statusSummaryOrder {
            if status == .stopped {
                for unverified in [false, true] {
                    let key = StatusBucketKey(status: .stopped, backgroundUnverified: unverified)
                    if let count = bucket[key], count > 0 {
                        result.append(StatusCount(status: .stopped, backgroundUnverified: unverified, count: count))
                    }
                }
            } else {
                let key = StatusBucketKey(status: status, backgroundUnverified: false)
                if let count = bucket[key], count > 0 {
                    result.append(StatusCount(status: status, backgroundUnverified: false, count: count))
                }
            }
        }
        return result
    }

    static func isWarningState(isReadOnly: Bool, warning: String?) -> Bool {
        if isReadOnly { return true }
        if let warning, !warning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        return false
    }

    static var shutdownRecordFolderDisplay: String {
        if let state = ClaudeTestRoots.state {
            let path = Edition.display(state)
            return path.hasSuffix("/") ? path : path + "/"
        }
        return "~/Library/Application Support/\(Edition.formalSupportDir.lastPathComponent)/"
    }

    /// 失敗紀錄在確認已閱後後端會回到 idle 但維持 isReadOnly：
    /// 僅 .corrupt 顯示移走／刪除檔案指引；.io 提示暫時無法讀寫、原檔未動，請稍後重開再試。
    static func warningMessage(
        phase: ShutdownPhase,
        isReadOnly: Bool,
        warning: String?,
        failureKind: ShutdownFailureKind? = nil
    ) -> String? {
        if phase == .idle && isReadOnly {
            switch failureKind {
            case .corrupt:
                return L("收工紀錄檔無法讀取（可能損毀，或是由較新版本寫的），已保留原檔未覆寫；自動作業已恢復，但無法開始新的收工。要再使用收工，請先把 \(shutdownRecordFolderDisplay) 底下的 shutdown-capsule.json 移到別的資料夾保存（請不要刪除），再重開 codenv。")
            case .io:
                return L("暫時無法讀寫收工紀錄，原檔未動；自動作業已恢復，但無法開始新的收工。請保留紀錄檔，稍後重開 codenv 再試。")
            case nil:
                break
            }
        }
        if let warning, !warning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return warning
        }
        if isReadOnly {
            return L("收工紀錄目前為唯讀狀態，本視窗僅供檢視。")
        }
        return nil
    }

    /// Popover 內會變更狀態的按鈕在唯讀或有警告時一律停用。
    static func arePopoverActionsDisabled(isReadOnly: Bool, warning: String?) -> Bool {
        isWarningState(isReadOnly: isReadOnly, warning: warning)
    }

    /// 「取消收工」依後端 cancel() 守衛：
    /// 倒數中且非唯讀（防休眠警告不影響取消），或開始收工待寫落盤中（phase == .idle && startPending）且非唯讀。
    static func canCancel(
        phase: ShutdownPhase,
        isReadOnly: Bool,
        warning: String?,
        startPending: Bool = false
    ) -> Bool {
        guard !isReadOnly else { return false }
        if case .counting = phase { return true }
        if phase == .idle && startPending { return true }
        return false
    }

    /// finished 階段的「確認已閱並返回待機」即使在唯讀或有警告時也維持可按，
    /// 讓壞檔等警告狀態下仍可呼叫 acknowledgeAll() 恢復監督。
    static func canAcknowledge(phase: ShutdownPhase, isReadOnly: Bool, warning: String?) -> Bool {
        phase == .finished
    }

    /// finished 階段有未閱待續項目時，禁止直接重新開始新收工，避免靜默覆蓋未閱紀錄。
    static func canOfferRestartFromFinished(pendingReview: [ShutdownEntry], isReadOnly: Bool, warning: String?) -> Bool {
        !arePopoverActionsDisabled(isReadOnly: isReadOnly, warning: warning) && pendingReview.isEmpty
    }

    /// finished 階段 popover 的副標題：有警告／唯讀且待續為空時，不顯示「沒有未收好」。
    static func finishedSummarySubtitle(pendingReviewCount: Int, isReadOnly: Bool, warning: String?) -> String {
        if pendingReviewCount > 0 {
            return L("尚有 \(pendingReviewCount) 個聊天室還沒收好或待查。")
        }
        if isWarningState(isReadOnly: isReadOnly, warning: warning) {
            return L("無法讀取上次收工紀錄，不能確認哪些聊天室未收好。")
        }
        return L("本次收工沒有未收好的聊天室。")
    }

    /// 待續清單 sheet 在 pendingReview 為空時的說明：有警告／唯讀時，不顯示「沒有尚未收好的聊天室」。
    static func emptyPendingReviewMessage(isReadOnly: Bool, warning: String?) -> String {
        if isWarningState(isReadOnly: isReadOnly, warning: warning) {
            return L("無法讀取上次收工紀錄，不能確認哪些聊天室未收好。")
        }
        return L("上次收工沒有尚未收好的聊天室。")
    }

    static func statusTint(_ status: ShutdownStatus) -> Color {
        switch status {
        case .stopped:
            return .green
        case .working, .queued, .backgroundPending:
            return .indigo
        case .awaitingApproval, .held, .addedDuringShutdown:
            return .orange
        case .notStopped, .interrupted:
            return .red
        case .idleBeforeSend, .skipped, .archived, .offline:
            return .secondary
        }
    }
}

/// 側欄頂端「收工」膠囊（掛於 UnattendedModePill 旁，樣式與其一致）。
struct ShutdownCapsulePill: View {
    @EnvironmentObject var controller: ShutdownCapsuleController
    @Environment(\.uiScale) private var s
    /// 側欄標題列太窄時，待機中的膠囊只留圓點（倒數、啟動中、已收工、警示一律照常顯示文字）
    var compact = false

    @State private var showingPopover = false
    @State private var showingSheet = false
    @State private var customMinutesText = "15"
    @State private var confirmingRestart = false

    private var hasAlert: Bool {
        ShutdownCapsulePresentation.isWarningState(isReadOnly: controller.isReadOnly, warning: controller.warning)
    }

    private var warningText: String? {
        ShutdownCapsulePresentation.warningMessage(
            phase: controller.phase,
            isReadOnly: controller.isReadOnly,
            warning: controller.warning,
            failureKind: controller.failureKind
        )
    }

    private var actionsDisabled: Bool {
        ShutdownCapsulePresentation.arePopoverActionsDisabled(isReadOnly: controller.isReadOnly, warning: controller.warning)
    }

    /// 側欄太窄時待機膠囊只留圓點（倒數、啟動中、已收工、警示一律顯示文字）
    private var compactDotOnly: Bool {
        compact && controller.phase == .idle && !controller.startPending && !hasAlert
    }

    private var parsedCustomMinutes: Int? {
        ShutdownCapsulePresentation.parseCustomMinutes(customMinutesText)
    }

    private var dotColor: Color {
        if hasAlert { return .red }
        switch controller.phase {
        case .idle:
            return controller.startPending ? Color.indigo : Color.secondary.opacity(0.45)
        case .counting:
            return Color.indigo
        case .finished:
            return controller.pendingReview.isEmpty ? Color.green : Color.orange
        }
    }

    private var fillColor: Color {
        if hasAlert { return Color.red.opacity(0.15) }
        switch controller.phase {
        case .idle:
            return controller.startPending ? Color.indigo.opacity(0.16) : Color.primary.opacity(0.06)
        case .counting:
            return Color.indigo.opacity(0.16)
        case .finished:
            return controller.pendingReview.isEmpty ? Color.green.opacity(0.16) : Color.orange.opacity(0.18)
        }
    }

    private var borderColor: Color {
        if hasAlert { return Color.red.opacity(0.55) }
        switch controller.phase {
        case .idle:
            return controller.startPending ? Color.indigo.opacity(0.55) : Color.primary.opacity(0.10)
        case .counting:
            return Color.indigo.opacity(0.55)
        case .finished:
            return controller.pendingReview.isEmpty ? Color.green.opacity(0.50) : Color.orange.opacity(0.55)
        }
    }

    private var helpText: String {
        if let warn = warningText { return warn }
        switch controller.phase {
        case .idle:
            if controller.startPending {
                return L("正在啟動收工。點一下可取消收工。")
            }
            return L("設定收工倒數，通知工作中聊天室在期限前收尾並停下。")
        case .counting:
            return L("收工倒數中。點一下查看各聊天室收尾進度或取消收工。")
        case .finished:
            return L("已收工。點一下查看收工結果與待續清單，或確認已閱並返回待機。")
        }
    }

    var body: some View {
        Button(action: {
            confirmingRestart = false
            showingPopover.toggle()
        }) {
            HStack(spacing: 4) {
                if hasAlert {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10 * s))
                        .foregroundStyle(Color.red)
                }
                Circle()
                    .fill(dotColor)
                    .frame(width: 6 * s, height: 6 * s)
                    // 圓點狀態沒有文字時，按鈕的無障礙名稱靠這顆圓點；其他狀態用按鈕裡的文字（倒數會自己更新）
                    .accessibilityHidden(!compactDotOnly)
                    .accessibilityLabel(Text(L("收工")))
                if case .counting = controller.phase {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(ShutdownCapsulePresentation.formatRemaining(controller.remaining(at: ctx.date)))
                            .font(InterfaceFont.swiftUIFont(size: 11 * s, weight: .semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                } else if !compactDotOnly {
                    Text(ShutdownCapsulePresentation.pillLabel(
                        phase: controller.phase,
                        remaining: nil,
                        startPending: controller.startPending
                    ))
                        .font(InterfaceFont.swiftUIFont(size: 11 * s, weight: (controller.phase == .idle && !controller.startPending) ? .regular : .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(fillColor)
            )
            .overlay(
                Capsule()
                    .strokeBorder(borderColor, lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
        .help(helpText)
        .popover(isPresented: $showingPopover, arrowEdge: .bottom) {
            popoverBody
        }
        .sheet(isPresented: $showingSheet) {
            ShutdownPendingSheet(controller: controller)
        }
    }

    @ViewBuilder
    private var popoverBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let warn = warningText {
                ShutdownWarningBanner(message: warn)
            }
            switch controller.phase {
            case .idle:
                if controller.startPending {
                    startPendingPopoverContent
                } else {
                    idlePopoverContent
                }
            case .counting:
                countingPopoverContent
            case .finished:
                finishedPopoverContent
            }
        }
        .padding(12)
        .frame(width: 288)
    }

    private var idlePopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("設定收工時間"))
                    .font(InterfaceFont.swiftUIFont(size: 13 * s, weight: .semibold))
                Text(L("通知工作中聊天室在期限前完成目前步驟並停下"))
                    .font(InterfaceFont.swiftUIFont(size: 11 * s))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            durationPickerSection

            HStack {
                Spacer()
                Button(L("取消")) {
                    showingPopover = false
                }
                .controlSize(.small)
                Button(L("確定")) {
                    commitStart()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(actionsDisabled || parsedCustomMinutes == nil)
            }
        }
    }

    private var startPendingPopoverContent: some View {
        let canCancel = ShutdownCapsulePresentation.canCancel(
            phase: controller.phase,
            isReadOnly: controller.isReadOnly,
            warning: controller.warning,
            startPending: controller.startPending
        )
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("正在啟動收工…"))
                    .font(InterfaceFont.swiftUIFont(size: 13 * s, weight: .semibold))
                Text(L("正在等待寫入收工紀錄，完成後會送出通知並開始倒數。"))
                    .font(InterfaceFont.swiftUIFont(size: 11 * s))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(L("關閉")) {
                    showingPopover = false
                }
                .controlSize(.small)
                Button(L("取消收工"), role: .destructive) {
                    controller.cancel()
                    showingPopover = false
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!canCancel)
            }
        }
    }

    private var countingPopoverContent: some View {
        let counts = ShutdownCapsulePresentation.statusCounts(from: controller.entries)
        let canCancel = ShutdownCapsulePresentation.canCancel(
            phase: controller.phase,
            isReadOnly: controller.isReadOnly,
            warning: controller.warning,
            startPending: controller.startPending
        )
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L("收工倒數中"))
                    .font(InterfaceFont.swiftUIFont(size: 13 * s, weight: .semibold))
                Spacer()
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(ShutdownCapsulePresentation.formatRemaining(controller.remaining(at: ctx.date)))
                        .font(InterfaceFont.swiftUIFont(size: 12 * s, weight: .semibold))
                        .foregroundStyle(Color.indigo)
                        .monospacedDigit()
                }
            }

            statusSummaryList(counts)

            Text(L("取消會停止倒數並恢復自動監督，不會對聊天室廣播取消訊息。"))
                .font(InterfaceFont.swiftUIFont(size: 10.5 * s))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button(L("關閉")) {
                    showingPopover = false
                }
                .controlSize(.small)
                Button(L("取消收工"), role: .destructive) {
                    controller.cancel()
                    showingPopover = false
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!canCancel)
            }
        }
    }

    private var finishedPopoverContent: some View {
        let counts = ShutdownCapsulePresentation.statusCounts(from: controller.entries)
        let canRestart = ShutdownCapsulePresentation.canOfferRestartFromFinished(
            pendingReview: controller.pendingReview,
            isReadOnly: controller.isReadOnly,
            warning: controller.warning
        )
        let canAck = ShutdownCapsulePresentation.canAcknowledge(
            phase: controller.phase,
            isReadOnly: controller.isReadOnly,
            warning: controller.warning
        )
        let summarySubtitle = ShutdownCapsulePresentation.finishedSummarySubtitle(
            pendingReviewCount: controller.pendingReview.count,
            isReadOnly: controller.isReadOnly,
            warning: controller.warning
        )
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("已收工"))
                    .font(InterfaceFont.swiftUIFont(size: 13 * s, weight: .semibold))
                Text(summarySubtitle)
                    .font(InterfaceFont.swiftUIFont(size: 11 * s))
                    .foregroundStyle(controller.pendingReview.isEmpty ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !counts.isEmpty {
                statusSummaryList(counts)
            }

            VStack(alignment: .leading, spacing: 6) {
                Button(L("查看結果與待續")) {
                    showingPopover = false
                    showingSheet = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                .disabled(actionsDisabled)

                Button(L("確認已閱並返回待機")) {
                    controller.acknowledgeAll()
                    showingPopover = false
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                .disabled(!canAck)

                if confirmingRestart && canRestart {
                    Divider()
                    Text(L("確認已閱本次紀錄並開始新收工："))
                        .font(InterfaceFont.swiftUIFont(size: 11 * s, weight: .medium))
                    durationPickerSection
                    HStack {
                        Button(L("取消")) {
                            confirmingRestart = false
                        }
                        .controlSize(.small)
                        Spacer()
                        Button(L("確認已閱並重新開始")) {
                            commitRestartAfterAck()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(actionsDisabled || parsedCustomMinutes == nil)
                    }
                } else {
                    Button(L("重新開始新收工")) {
                        confirmingRestart = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .disabled(!canRestart)

                    if !controller.pendingReview.isEmpty {
                        Text(L("尚有未確認的待續紀錄，請先查看並確認已閱後再開始新收工。"))
                            .font(InterfaceFont.swiftUIFont(size: 10.5 * s))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private var durationPickerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                ForEach(ShutdownCapsulePresentation.presetMinutes, id: \.self) { mins in
                    let selected = parsedCustomMinutes == mins
                    Button(L("\(mins)分")) {
                        customMinutesText = "\(mins)"
                    }
                    .buttonStyle(.bordered)
                    .tint(selected ? .indigo : .secondary)
                    .controlSize(.small)
                    .disabled(actionsDisabled)
                }
            }

            HStack(spacing: 6) {
                Text(L("自訂"))
                    .font(InterfaceFont.swiftUIFont(size: 11.5 * s))
                    .foregroundStyle(.secondary)
                TextField("1–240", text: $customMinutesText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 70)
                    .disabled(actionsDisabled)
                    .onSubmit {
                        if confirmingRestart {
                            commitRestartAfterAck()
                        } else {
                            commitStart()
                        }
                    }
                Text(L("分鐘（1～240）"))
                    .font(InterfaceFont.swiftUIFont(size: 11 * s))
                    .foregroundStyle(.secondary)
            }

            if parsedCustomMinutes == nil {
                Text(L("請輸入 1～240 的整數分鐘"))
                    .font(InterfaceFont.swiftUIFont(size: 10.5 * s))
                    .foregroundStyle(Color.red)
            }
        }
    }

    @ViewBuilder
    private func statusSummaryList(_ counts: [ShutdownCapsulePresentation.StatusCount]) -> some View {
        if counts.isEmpty {
            Text(L("目前沒有追蹤中的聊天室。"))
                .font(InterfaceFont.swiftUIFont(size: 11 * s))
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(counts) { item in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(ShutdownCapsulePresentation.statusTint(item.status))
                            .frame(width: 6 * s, height: 6 * s)
                        Text(item.label)
                            .font(InterfaceFont.swiftUIFont(size: 11.5 * s))
                        Spacer()
                        Text("\(item.count)")
                            .font(InterfaceFont.swiftUIFont(size: 11.5 * s, weight: .medium))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
        }
    }

    private func commitStart() {
        guard !actionsDisabled, let mins = parsedCustomMinutes else { return }
        controller.start(minutes: mins)
        showingPopover = false
    }

    private func commitRestartAfterAck() {
        guard ShutdownCapsulePresentation.canOfferRestartFromFinished(
            pendingReview: controller.pendingReview,
            isReadOnly: controller.isReadOnly,
            warning: controller.warning
        ), let mins = parsedCustomMinutes else { return }
        controller.acknowledgeAll()
        controller.start(minutes: mins)
        confirmingRestart = false
        showingPopover = false
    }
}

/// 收工待續清單視窗（唯讀檢視＋確認已閱；不觸發任何送訊息或喚醒聊天室）。
struct ShutdownPendingSheet: View {
    @ObservedObject var controller: ShutdownCapsuleController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.uiScale) private var s

    init(controller: ShutdownCapsuleController) {
        self.controller = controller
    }

    private var otherEntries: [ShutdownEntry] {
        let pendingIDs = Set(controller.pendingReview.map(\.id))
        return controller.entries.filter { !pendingIDs.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("收工待續清單"))
                    .font(InterfaceFont.swiftUIFont(size: 15 * s, weight: .semibold))
                Text(L("上次收工時這些聊天室還沒收好"))
                    .font(InterfaceFont.swiftUIFont(size: 12 * s))
                    .foregroundStyle(.secondary)
            }

            if let warn = ShutdownCapsulePresentation.warningMessage(
                phase: controller.phase,
                isReadOnly: controller.isReadOnly,
                warning: controller.warning,
                failureKind: controller.failureKind
            ) {
                ShutdownWarningBanner(message: warn)
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if controller.pendingReview.isEmpty {
                        Text(ShutdownCapsulePresentation.emptyPendingReviewMessage(
                            isReadOnly: controller.isReadOnly,
                            warning: controller.warning
                        ))
                            .font(InterfaceFont.swiftUIFont(size: 12 * s))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        ForEach(controller.pendingReview) { entry in
                            entryRow(entry)
                        }
                    }

                    if !otherEntries.isEmpty {
                        Divider()
                            .padding(.vertical, 4)
                        Text(L("本次其餘聊天室（\(otherEntries.count)）"))
                            .font(InterfaceFont.swiftUIFont(size: 11.5 * s, weight: .semibold))
                            .foregroundStyle(.secondary)
                        ForEach(otherEntries) { entry in
                            entryRow(entry)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()

            HStack(spacing: 8) {
                Text(L("確認已閱不會自動送出任何訊息，也不會喚醒聊天室。"))
                    .font(InterfaceFont.swiftUIFont(size: 11 * s))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L("關閉")) {
                    dismiss()
                }
                Button(L("確認已閱並返回待機")) {
                    controller.acknowledgeAll()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!ShutdownCapsulePresentation.canAcknowledge(
                    phase: controller.phase,
                    isReadOnly: controller.isReadOnly,
                    warning: controller.warning
                ))
            }
        }
        .padding(16)
        .frame(width: 520, height: 400)
    }

    private func entryRow(_ entry: ShutdownEntry) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(ShutdownCapsulePresentation.statusTint(entry.status))
                .frame(width: 7 * s, height: 7 * s)

            Text(controller.displayName(for: entry.id))
                .font(InterfaceFont.swiftUIFont(size: 12.5 * s, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)

            Text(ShutdownCapsulePresentation.engineDisplayName(entry.engine))
                .font(InterfaceFont.swiftUIFont(size: 10.5 * s))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.primary.opacity(0.07)))

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 2) {
                Text(ShutdownCapsulePresentation.statusLabel(for: entry))
                    .font(InterfaceFont.swiftUIFont(size: 11.5 * s, weight: .medium))
                    .foregroundStyle(ShutdownCapsulePresentation.statusTint(entry.status))
                if entry.backgroundTasks > 0 {
                    Text(L("背景任務 \(entry.backgroundTasks) 個"))
                        .font(InterfaceFont.swiftUIFont(size: 10 * s))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.04)))
    }
}

private struct ShutdownWarningBanner: View {
    let message: String
    @Environment(\.uiScale) private var s

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12 * s))
                .foregroundStyle(Color.red)
            Text(message)
                .font(InterfaceFont.swiftUIFont(size: 11 * s))
                .foregroundStyle(Color.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.red.opacity(0.10)))
    }
}
