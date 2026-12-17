import SwiftUI
import AppKit

/// 承載由 ClaudeAccountManager 建立的官方 CLI 登入終端（TerminalPane）。
/// 畫面不建立指令、不讀取認證或信箱，也不錄製終端內容。
struct ClaudeLoginTerminalHost: NSViewRepresentable {
    let pane: TerminalPane
    var shouldFocus: Bool = true

    final class ContainerView: NSView {
        weak var hostedPane: TerminalPane?
        var shouldFocus: Bool = true

        override func layout() {
            super.layout()
            hostedPane?.frame = bounds
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if shouldFocus {
                focusTerminalIfNeeded()
            }
        }

        func attach(_ pane: TerminalPane, shouldFocus: Bool) {
            let paneChanged = hostedPane !== pane
            let focusRestored = !self.shouldFocus && shouldFocus
            self.shouldFocus = shouldFocus
            if paneChanged {
                hostedPane?.removeFromSuperview()
                if pane.superview !== self {
                    pane.removeFromSuperview()
                    pane.autoresizingMask = [.width, .height]
                    addSubview(pane)
                }
                hostedPane = pane
            }
            pane.frame = bounds
            pane.applyTheme()
            if shouldFocus && (paneChanged || focusRestored) {
                focusTerminalIfNeeded()
            }
        }

        func detach() {
            if let pane = hostedPane, pane.superview === self {
                pane.removeFromSuperview()
            }
            hostedPane = nil
        }

        func focusTerminalIfNeeded() {
            guard shouldFocus, let window, let pane = hostedPane, pane.superview === self else { return }
            if window.firstResponder !== pane.terminal {
                DispatchQueue.main.async { [weak self, weak window, weak pane] in
                    guard let self, self.shouldFocus, let window, let pane, pane.window === window else { return }
                    window.makeFirstResponder(pane.terminal)
                }
            }
        }
    }

    func makeNSView(context: Context) -> ContainerView {
        let container = ContainerView(frame: .zero)
        container.attach(pane, shouldFocus: shouldFocus)
        return container
    }

    func updateNSView(_ nsView: ContainerView, context: Context) {
        nsView.attach(pane, shouldFocus: shouldFocus)
    }

    static func dismantleNSView(_ nsView: ContainerView, coordinator: ()) {
        nsView.detach()
    }
}

/// 官方 Claude CLI 互動登入視窗外框：取消前先確認，確認後才呼叫 onCancel（不綁定 Esc／cancelAction 快捷鍵）。
struct ClaudeLoginView: View {
    let accountName: String
    let pane: TerminalPane
    let onCancel: () -> Void
    @State private var confirmingCancel = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "terminal")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(L("登入 Claude 帳號：\(accountName)"))
                        .font(.headline)
                    Text(L("以下為官方 Claude CLI 登入終端，瀏覽器授權與輸入由官方 CLI 處理。codenv 不讀取憑證或信箱，也不錄製終端內容。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            ClaudeLoginTerminalHost(pane: pane, shouldFocus: !confirmingCancel)
                .frame(minWidth: 640, minHeight: 380)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                )

            HStack {
                Text(L("完成登入並結束終端後，視窗會自動關閉並重新檢查狀態。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L("取消登入")) {
                    confirmingCancel = true
                }
            }
        }
        .padding(16)
        .frame(width: 680, height: 480)
        .interactiveDismissDisabled(true)
        .alert(L("取消登入「\(accountName)」？"), isPresented: $confirmingCancel) {
            Button(L("繼續登入"), role: .cancel) {}
            Button(L("取消登入"), role: .destructive) {
                onCancel()
            }
        } message: {
            Text(L("將終止進行中的官方 Claude CLI 登入終端；若尚未完成授權，稍後需要重新發起登入。"))
        }
    }
}
