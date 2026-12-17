import SwiftUI
import AppKit

/// 獨立的「Claude 帳號」設定頁（供 SettingsView 掛為獨立分頁使用）。
struct ClaudeAccountSettingsView: View {
    @ObservedObject var store: Store
    @ObservedObject var manager: ClaudeAccountManager

    init(store: Store) {
        self.store = store
        self.manager = store.claudeAccountManager
    }

    var body: some View {
        Form {
            ClaudeAccountSettingsContent(manager: manager)
        }
        .formStyle(.grouped)
    }
}

/// 命名對齊 Settings.swift 的其他分頁（SchedulesPage、DataPage）。
typealias ClaudeAccountsPage = ClaudeAccountSettingsView

/// 可獨立放在 Form 內、也可內嵌在「對話」設定頁的「Claude 帳號」區塊。
struct ClaudeAccountSettingsContent: View {
    @ObservedObject var manager: ClaudeAccountManager

    @State private var newAlias = ""
    @State private var feedbackError: String?
    @State private var feedbackInfo: String?
    @State private var renamingID: UUID?
    @State private var renameDraft = ""
    @State private var pendingRemove: ClaudeAccountManager.Row?
    @State private var showingLoginSheet = false
    @State private var confirmingCancelLogin = false
    @State private var pendingCancelReopenSheet = false
    @State private var cancelConfirmed = false
    @FocusState private var renameFieldFocused: Bool

    var body: some View {
        Section(L("Claude 帳號")) {
            VStack(alignment: .leading, spacing: 10) {
                Text(L("每個額外帳號使用獨立設定目錄並由官方 Claude CLI 管理登入；codenv 不讀取或保存憑證與信箱。空白的 Claude 聊天室可選擇要使用的帳號並行工作。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                defaultAccountRow

                if manager.rows.isEmpty {
                    Divider()
                    Text(L("尚未新增額外帳號。在下方輸入本機別名即可新增，之後在空白的 Claude 聊天室指定使用。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(manager.rows) { row in
                        Divider()
                        accountRow(row)
                    }
                }

                Divider()

                addAccountBar

                if let err = feedbackError, !err.isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(.top, 1)
                        Text(LV(err))
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if let info = feedbackInfo, !info.isEmpty {
                    Text(LV(info))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 2)
            .onAppear {
                showingLoginSheet = (manager.loginPane != nil)
            }
            .onChange(of: manager.loginPane != nil) { _, active in
                showingLoginSheet = active
                if !active {
                    confirmingCancelLogin = false
                    pendingCancelReopenSheet = false
                    cancelConfirmed = false
                }
            }
            .onChange(of: showingLoginSheet) { _, shown in
                if shown {
                    cancelConfirmed = false
                }
            }
            .sheet(isPresented: $showingLoginSheet, onDismiss: handleLoginSheetDismiss) {
                if let pane = manager.loginPane {
                    ClaudeLoginView(accountName: activeLoginAccountName, pane: pane) {
                        confirmCancelActiveLogin()
                    }
                }
            }
            .alert(L("取消登入「\(activeLoginAccountName)」？"), isPresented: $confirmingCancelLogin) {
                Button(L("繼續登入"), role: .cancel) {
                    let shouldReopen = pendingCancelReopenSheet
                    pendingCancelReopenSheet = false
                    if shouldReopen, manager.loginPane != nil {
                        showingLoginSheet = true
                    }
                }
                Button(L("取消登入"), role: .destructive) {
                    pendingCancelReopenSheet = false
                    confirmCancelActiveLogin()
                }
            } message: {
                Text(L("將終止進行中的官方 Claude CLI 登入終端；若尚未完成授權，稍後需要重新發起登入。"))
            }
            .confirmationDialog(
                L("解除登錄「\(pendingRemove?.name ?? "")」？"),
                isPresented: Binding(
                    get: { pendingRemove != nil },
                    set: { if !$0 { pendingRemove = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button(L("解除登錄"), role: .destructive) {
                    confirmRemove()
                }
                Button(L("取消"), role: .cancel) {
                    pendingRemove = nil
                }
            } message: {
                Text(L("只會從 codenv 清單移除此帳號，不會刪除本機目錄或官方 CLI 登入狀態。若仍有聊天室或登入終端使用這個帳號，將無法解除。"))
            }
        }
    }

    private var defaultAccountRow: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(L("預設"))
                        .fontWeight(.medium)
                    statusBadge(L("系統預設"), color: .accentColor)
                }
                Text(L("沿用本機既有 Claude 設定，預設聊天室行為不變，不可改名或解除登錄。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func accountRow(_ row: ClaudeAccountManager.Row) -> some View {
        let isLoggingInThis = manager.loginAccountID == row.id && manager.loginPane != nil
        let isAnyLoggingIn = manager.loginPane != nil
        let isDisabled = row.status == "已停用"

        VStack(alignment: .leading, spacing: 6) {
            if renamingID == row.id {
                HStack(spacing: 8) {
                    TextField(L("本機別名（勿填信箱）"), text: $renameDraft)
                        .textFieldStyle(.roundedBorder)
                        .focused($renameFieldFocused)
                        .onSubmit { commitRename(row.id) }
                        .onExitCommand { cancelRename() }
                    Button(L("儲存")) { commitRename(row.id) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button(L("取消")) { cancelRename() }
                        .controlSize(.small)
                }
            } else {
                HStack(alignment: .center, spacing: 8) {
                    Text(row.name)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    statusBadge(LV(row.status), color: statusColor(row.status), spinning: row.status == "登入中")
                    Spacer(minLength: 8)

                    if isLoggingInThis {
                        Button(L("開啟終端")) {
                            showingLoginSheet = true
                        }
                        .controlSize(.small)
                        Button(L("取消登入")) {
                            requestCancelActiveLogin(reopenSheetOnContinue: false)
                        }
                        .controlSize(.small)
                    } else {
                        Button(row.status == "已登入" ? L("重新登入") : L("登入")) {
                            startLogin(row)
                        }
                        .controlSize(.small)
                        .disabled(isDisabled || isAnyLoggingIn)

                        Button(L("重新檢查")) {
                            recheck(row)
                        }
                        .controlSize(.small)
                        .disabled(manager.loginAccountID == row.id)

                        Button(L("改名")) {
                            beginRename(row)
                        }
                        .controlSize(.small)
                        .disabled(manager.loginAccountID == row.id)

                        Button(L("解除登錄"), role: .destructive) {
                            feedbackError = nil
                            feedbackInfo = nil
                            pendingRemove = row
                        }
                        .controlSize(.small)
                        .disabled(manager.loginAccountID == row.id)
                    }
                }
            }

            if let warning = row.warning {
                Label(LV(warning), systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let reason = row.blockedReason, !reason.isEmpty {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: isDisabled ? "exclamationmark.triangle.fill" : "info.circle")
                        .font(.caption)
                        .foregroundStyle(isDisabled ? .red : .orange)
                        .padding(.top, 1)
                    Text(LV(reason))
                        .font(.caption)
                        .foregroundStyle(isDisabled ? .red : .orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var addAccountBar: some View {
        HStack(spacing: 8) {
            TextField(L("新增帳號別名（例如：工作、備用；勿填信箱）"), text: $newAlias)
                .textFieldStyle(.roundedBorder)
                .onSubmit { addAccount() }
            Button(L("新增")) {
                addAccount()
            }
            .disabled(newAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func statusBadge(_ text: String, color: Color, spinning: Bool = false) -> some View {
        HStack(spacing: 4) {
            if spinning {
                ProgressView()
                    .controlSize(.mini)
            }
            Text(text)
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(color.opacity(0.14)))
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "已登入": return .green
        case "登入中": return .accentColor
        case "未登入": return .orange
        case "已停用": return .red
        default: return .secondary
        }
    }

    // MARK: - 操作

    private func addAccount() {
        let draft = newAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.isEmpty else { return }
        feedbackError = nil
        feedbackInfo = nil
        let beforeCount = manager.rows.count
        if let err = manager.add(name: draft) {
            feedbackError = err
            if manager.rows.count > beforeCount {
                newAlias = ""
            }
        } else {
            newAlias = ""
            feedbackInfo = L("已新增帳號「\(draft)」。")
        }
    }

    private func beginRename(_ row: ClaudeAccountManager.Row) {
        feedbackError = nil
        feedbackInfo = nil
        renamingID = row.id
        renameDraft = row.name
        DispatchQueue.main.async { renameFieldFocused = true }
    }

    private func cancelRename() {
        renamingID = nil
        renameDraft = ""
    }

    private func commitRename(_ id: UUID) {
        let draft = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.isEmpty else { return }
        feedbackError = nil
        feedbackInfo = nil
        if let err = manager.rename(id: id, name: draft) {
            feedbackError = err
        } else {
            renamingID = nil
            renameDraft = ""
            feedbackInfo = L("已改名為「\(draft)」。")
        }
    }

    private func confirmRemove() {
        guard let row = pendingRemove else { return }
        pendingRemove = nil
        feedbackError = nil
        feedbackInfo = nil
        if let err = manager.remove(id: row.id) {
            feedbackError = err
        } else {
            if renamingID == row.id { cancelRename() }
            feedbackInfo = L("已解除登錄「\(row.name)」。")
        }
    }

    private var activeLoginAccountName: String {
        manager.rows.first(where: { $0.id == manager.loginAccountID })?.name ?? L("Claude 帳號")
    }

    private func startLogin(_ row: ClaudeAccountManager.Row) {
        feedbackError = nil
        feedbackInfo = nil
        if let err = manager.login(id: row.id) {
            feedbackError = err
        } else {
            cancelConfirmed = false
            pendingCancelReopenSheet = false
            confirmingCancelLogin = false
            showingLoginSheet = (manager.loginPane != nil)
        }
    }

    private func recheck(_ row: ClaudeAccountManager.Row) {
        feedbackError = nil
        feedbackInfo = nil
        if let err = manager.recheck(id: row.id) {
            feedbackError = err
        } else if let updated = manager.rows.first(where: { $0.id == row.id }) {
            feedbackInfo = L("「\(updated.name)」狀態：\(LV(updated.status))")
        }
    }

    private func requestCancelActiveLogin(reopenSheetOnContinue: Bool) {
        guard manager.loginPane != nil else { return }
        pendingCancelReopenSheet = reopenSheetOnContinue
        confirmingCancelLogin = true
    }

    private func confirmCancelActiveLogin() {
        let wasShowingSheet = showingLoginSheet
        cancelConfirmed = wasShowingSheet
        manager.cancelLogin()
        showingLoginSheet = false
    }

    private func handleLoginSheetDismiss() {
        if cancelConfirmed {
            cancelConfirmed = false
            return
        }
        guard manager.loginPane != nil else { return }
        DispatchQueue.main.async {
            guard manager.loginPane != nil, !cancelConfirmed else { return }
            requestCancelActiveLogin(reopenSheetOnContinue: true)
        }
    }
}
