import SwiftUI

/// 模型浮動面板內的 Claude 帳號顯示與選擇元件（內嵌展開式，避免系統彈出選單觸發 FloatingPanel 自動關閉）。
/// 有 selectionBlockReason 時選單停用並顯示原因；不組指令、不讀認證或信箱。
struct ClaudeAccountMenu: View {
    @ObservedObject var manager: ClaudeAccountManager
    let selectedAccountID: UUID?
    let blockReason: String?
    @Binding var errorMessage: String?
    @Binding var expanded: Bool
    let onSelect: (UUID?) -> Void
    let onManageAccounts: () -> Void
    let onToggleExpand: () -> Void

    private var currentRow: ClaudeAccountManager.Row? {
        guard let id = selectedAccountID else { return nil }
        return manager.rows.first(where: { $0.id == id })
    }

    private var isUnknownAccount: Bool {
        selectedAccountID != nil && currentRow == nil
    }

    private var currentAlias: String {
        if selectedAccountID == nil { return L("預設") }
        return currentRow?.name ?? L("未知帳號")
    }

    private var isBlocked: Bool {
        guard let blockReason else { return false }
        return !blockReason.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: {
                guard !isBlocked else { return }
                expanded.toggle()
                onToggleExpand()
            }) {
                HStack(spacing: 6) {
                    Image(systemName: isBlocked ? "lock.fill" : "person.crop.circle")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isUnknownAccount ? .red : .secondary)
                    Text(L("Claude 帳號"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 6)
                    Text(currentAlias)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isUnknownAccount ? Color.red : (isBlocked ? Color.secondary : Color.primary))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let status = currentRow?.status {
                        statusPill(status)
                    }
                    if !isBlocked {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(HoverPlain())
            .disabled(isBlocked)
            .help(isBlocked ? LV(blockReason ?? "") : L("選擇這個聊天室使用的 Claude 帳號"))

            if let blockReason, !blockReason.isEmpty {
                Text(LV(blockReason))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
            } else if isUnknownAccount {
                Text(L("找不到此聊天室綁定的帳號，請改選可用帳號或重新檢查設定。"))
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
            }

            if expanded && !isBlocked {
                VStack(alignment: .leading, spacing: 2) {
                    accountOptionRow(
                        id: nil,
                        title: L("預設"),
                        status: nil,
                        blockedReason: nil,
                        checked: selectedAccountID == nil,
                        disabled: false
                    )

                    ForEach(manager.rows) { row in
                        accountOptionRow(
                            id: row.id,
                            title: row.name,
                            status: row.status,
                            blockedReason: row.blockedReason,
                            checked: selectedAccountID == row.id,
                            disabled: row.status == "已停用" || row.status == "登入中"
                        )
                    }

                    Divider()
                        .opacity(0.35)
                        .padding(.vertical, 3)
                        .padding(.horizontal, 6)

                    Button(action: onManageAccounts) {
                        HStack(spacing: 6) {
                            Image(systemName: "gearshape")
                                .font(.system(size: 11))
                            Text(L("管理 Claude 帳號…"))
                                .font(.system(size: 12))
                            Spacer()
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(HoverPlain())
                }
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.white.opacity(0.05))
                )
            }

            if let err = errorMessage, !err.isEmpty {
                Text(LV(err))
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
            }
        }
    }

    private func accountOptionRow(
        id: UUID?,
        title: String,
        status: String?,
        blockedReason: String?,
        checked: Bool,
        disabled: Bool
    ) -> some View {
        Button(action: {
            if id == selectedAccountID {
                errorMessage = nil
                expanded = false
                onToggleExpand()
                return
            }
            onSelect(id)
        }) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 13))
                        .foregroundStyle(disabled ? Color.secondary : Color.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let status {
                        statusPill(status)
                    } else {
                        Text(L("系統預設"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 6)
                    if checked {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                if let blockedReason, !blockedReason.isEmpty {
                    Text(LV(blockedReason))
                        .font(.caption2)
                        .foregroundStyle(status == "已停用" ? Color.red.opacity(0.9) : Color.orange.opacity(0.9))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverPlain())
        .disabled(disabled)
        .help(blockedReason.map(LV) ?? "")
    }

    private func statusPill(_ status: String) -> some View {
        let color = statusColor(status)
        return Text(LV(status))
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.16)))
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
}
