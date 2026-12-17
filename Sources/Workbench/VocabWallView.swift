import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 單字區預設畫面：字庫牆（格狀書架、封面／色塊、單行書名、進度條與百分比、左上拖曳點排序、同步與設定）。
struct VocabWallView: View {
    @Environment(\.uiScale) private var s
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: VocabViewModel
    @ObservedObject var store: VocabStore
    var onRequestCardFocus: () -> Void = {}

    @State private var showSettingsPopover = false

    private var gridColumns: [GridItem] {
        [GridItem(.adaptive(minimum: 175 * s, maximum: 230 * s), spacing: 14 * s, alignment: .top)]
    }

    var body: some View {
        VStack(spacing: 0) {
            wallHeaderBar
            Divider().opacity(0.35)
            if let notice = model.wallNotice {
                wallNoticeBanner(notice)
            }
            if model.visibleDecks.isEmpty {
                emptyWallState
            } else {
                ScrollView {
                    LazyVGrid(columns: gridColumns, spacing: 16 * s) {
                        ForEach(model.visibleDecks, id: \.key) { deck in
                            VocabDeckTileView(
                                deck: deck,
                                coverImage: model.coverImage(for: deck),
                                percent: model.progressPercent(for: deck),
                                isDragging: model.draggingDeckKey == deck.key,
                                onOpen: {
                                    model.cancelDeckDrag()
                                    _ = model.enterDeck(deck)
                                    onRequestCardFocus()
                                }
                            )
                            .onDrag {
                                model.beginDeckDrag(deck.key)
                                return NSItemProvider(object: Self.dragPayload(for: deck.key) as NSString)
                            }
                            .onDrop(
                                of: [UTType.plainText],
                                delegate: Self.makeDropDelegate(targetKey: deck.key, model: model)
                            )
                        }
                    }
                    .padding(18 * s)
                }
                .onDrop(of: [UTType.plainText], isTargeted: nil) { _ in
                    withAnimation(.easeInOut(duration: 0.16)) {
                        model.cancelDeckDrag()
                    }
                    return false
                }
            }
        }
        .onDrop(of: [UTType.plainText], isTargeted: nil) { _ in
            withAnimation(.easeInOut(duration: 0.16)) {
                model.cancelDeckDrag()
            }
            return false
        }
        .onContinuousHover { phase in
            if case .active = phase, model.draggingDeckKey != nil {
                withAnimation(.easeInOut(duration: 0.16)) {
                    model.cancelDeckDrag()
                }
            }
        }
        .onDisappear {
            model.cancelDeckDrag()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            model.cancelDeckDrag()
        }
    }

    private var wallHeaderBar: some View {
        HStack(spacing: 10 * s) {
            Label {
                Text(L("單字庫"))
                    .font(InterfaceFont.swiftUIFont(size: 14 * s, weight: .semibold))
            } icon: {
                Image(systemName: "books.vertical")
                    .font(.system(size: 13 * s))
                    .foregroundStyle(Color.accentColor)
            }
            Spacer()
            syncMenu
            Button {
                model.cancelDeckDrag()
                showSettingsPopover.toggle()
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13 * s))
                    .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                    .frame(width: 24 * s, height: 24 * s)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("字庫設定"))
            .popover(isPresented: $showSettingsPopover, arrowEdge: .bottom) {
                VocabSettingsPopoverView(model: model, store: store)
            }
        }
        .padding(.horizontal, 16 * s)
        .padding(.vertical, 10 * s)
    }

    private var syncMenu: some View {
        Menu {
            if model.availableAdapters.isEmpty {
                Text(model.emptyAdaptersNotice)
                Divider()
                Button {
                    model.revealAdaptersFolder()
                } label: {
                    Label(L("在 Finder 顯示資料夾"), systemImage: "folder")
                }
            } else {
                ForEach(model.availableAdapters, id: \.self) { name in
                    Button(name) {
                        model.sync(name: name)
                        onRequestCardFocus()
                    }
                }
                Divider()
                Button {
                    model.revealAdaptersFolder()
                } label: {
                    Label(L("在 Finder 顯示資料夾"), systemImage: "folder")
                }
            }
        } label: {
            Label(
                model.isSyncing ? L("同步中…") : L("同步"),
                systemImage: "arrow.triangle.2.circlepath"
            )
            .font(InterfaceFont.swiftUIFont(size: 12 * s, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(model.isSyncMenuDisabled)
        .opacity(model.isSyncMenuDisabled ? 0.5 : 1)
        .help(model.syncMenuTooltip)
    }

    private func wallNoticeBanner(_ message: String) -> some View {
        HStack(spacing: 8 * s) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12.5 * s))
                .foregroundStyle(Color.green)
            Text(message)
                .font(InterfaceFont.swiftUIFont(size: 12.5 * s))
                .foregroundStyle(Color.primary.opacity(0.88))
            Spacer(minLength: 0)
            Button {
                model.clearWallNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5 * s, weight: .medium))
                    .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16 * s)
        .padding(.vertical, 8 * s)
        .background(colorScheme == .dark ? Color.white.opacity(0.05) : Color.primary.opacity(0.05))
    }

    private var emptyWallState: some View {
        VStack(spacing: 10 * s) {
            Image(systemName: "books.vertical")
                .font(.system(size: 32 * s))
                .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
            Text(L("目前沒有可顯示的字庫"))
                .font(InterfaceFont.swiftUIFont(size: 15 * s, weight: .semibold))
            Text(L("還沒有任何字庫。請由右上角「同步」匯入外部字庫。"))
                .font(InterfaceFont.swiftUIFont(size: 12.5 * s))
                .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                .multilineTextAlignment(.center)
        }
        .padding(32 * s)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    static func dragPayload(for key: VocabDeckKey) -> String {
        "\(key.source)\u{001F}\(key.deckID)"
    }

    @MainActor
    static func makeDropDelegate(targetKey: VocabDeckKey, model: VocabViewModel) -> VocabDeckDropDelegate {
        VocabDeckDropDelegate(
            targetKey: targetKey,
            draggingKey: { model.draggingDeckKey },
            onPreviewMove: { from, to in
                withAnimation(.easeInOut(duration: 0.16)) {
                    _ = model.previewMoveDeck(from: from, to: to)
                }
            },
            onPerformDrop: {
                model.commitDeckDrag()
            }
        )
    }
}

/// 單張字庫磚：左上六點拖曳點、直式書封（或色塊）、單行截斷書名、細進度條與熟練百分比。
private struct VocabDeckTileView: View {
    @Environment(\.uiScale) private var s
    @Environment(\.colorScheme) private var colorScheme
    let deck: VocabDeck
    let coverImage: NSImage?
    let percent: Double
    let isDragging: Bool
    let onOpen: () -> Void

    @State private var isHovering = false

    private var clampedFraction: Double {
        min(max(percent / 100.0, 0), 1)
    }

    private var roundedPercent: Int {
        Int(min(max(percent, 0), 100).rounded())
    }

    private var tileBackground: Color {
        if colorScheme == .dark {
            return isHovering
                ? Color(red: 0.17, green: 0.17, blue: 0.185)
                : Color(red: 0.14, green: 0.14, blue: 0.152)
        }
        return Color(nsColor: .controlBackgroundColor)
    }

    private var tileBorder: Color {
        if colorScheme == .dark {
            return isHovering ? Color.white.opacity(0.16) : Color.white.opacity(0.06)
        }
        return isHovering ? Color.primary.opacity(0.22) : Color.primary.opacity(0.08)
    }

    private var progressFillColor: Color {
        if roundedPercent >= 100 {
            return Color(red: 0.28, green: 0.74, blue: 0.44)
        }
        if roundedPercent >= 50 {
            return Color(red: 0.85, green: 0.58, blue: 0.18)
        }
        return Color(red: 0.86, green: 0.35, blue: 0.16)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10 * s) {
            ZStack(alignment: .topLeading) {
                coverView
                    .padding(.horizontal, 16 * s)
                    .padding(.top, 2 * s)

                VocabDragHandleView()
                    .padding(.top, 2 * s)
                    .padding(.leading, 0)
                    .help(L("拖曳以調整字庫順序"))
            }

            Text(deck.name)
                .font(InterfaceFont.swiftUIFont(size: 13.5 * s, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8 * s) {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(colorScheme == .dark ? Color.white.opacity(0.12) : Color.primary.opacity(0.12))
                        if clampedFraction > 0 {
                            Capsule()
                                .fill(progressFillColor)
                                .frame(width: max(4 * s, proxy.size.width * clampedFraction))
                        }
                    }
                }
                .frame(height: 3.5 * s)

                Text("\(roundedPercent)%")
                    .font(InterfaceFont.swiftUIFont(size: 11.5 * s).monospacedDigit())
                    .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                    .fixedSize()
            }
        }
        .padding(12 * s)
        .background(
            RoundedRectangle(cornerRadius: 11 * s, style: .continuous)
                .fill(tileBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11 * s, style: .continuous)
                .stroke(tileBorder, lineWidth: 1)
        )
        .opacity(isDragging ? 0.5 : 1)
        .contentShape(RoundedRectangle(cornerRadius: 11 * s, style: .continuous))
        .onHover { hovering in
            isHovering = hovering
        }
        .onTapGesture {
            onOpen()
        }
    }

    private var coverView: some View {
        ZStack {
            if let coverImage {
                Image(nsImage: coverImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                fallbackCoverBlock
            }
        }
        .frame(maxWidth: .infinity)
        .aspectRatio(0.73, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 7 * s, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7 * s, style: .continuous)
                .stroke(Color.white.opacity(colorScheme == .dark ? 0.08 : 0.14), lineWidth: 0.75)
        )
    }

    private var fallbackCoverBlock: some View {
        let pair = Self.colorPair(for: deck.key)
        return ZStack {
            LinearGradient(
                colors: [pair.0, pair.1],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            VStack(spacing: 8 * s) {
                Spacer(minLength: 4)
                Text(deck.name)
                    .font(InterfaceFont.swiftUIFont(size: 14.5 * s, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.95))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 10 * s)
                Spacer(minLength: 4)
                Text(L("\(deck.cards.count) 張"))
                    .font(InterfaceFont.swiftUIFont(size: 11 * s, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.75))
                    .padding(.horizontal, 8 * s)
                    .padding(.vertical, 3 * s)
                    .background(Capsule().fill(Color.black.opacity(0.22)))
            }
            .padding(.vertical, 12 * s)
        }
    }

    private static func colorPair(for key: VocabDeckKey) -> (Color, Color) {
        let palettes: [(Color, Color)] = [
            (Color(red: 0.20, green: 0.30, blue: 0.46), Color(red: 0.12, green: 0.18, blue: 0.30)),
            (Color(red: 0.18, green: 0.38, blue: 0.36), Color(red: 0.11, green: 0.24, blue: 0.24)),
            (Color(red: 0.44, green: 0.24, blue: 0.24), Color(red: 0.28, green: 0.14, blue: 0.16)),
            (Color(red: 0.36, green: 0.26, blue: 0.48), Color(red: 0.22, green: 0.15, blue: 0.32)),
            (Color(red: 0.46, green: 0.34, blue: 0.18), Color(red: 0.29, green: 0.21, blue: 0.11)),
            (Color(red: 0.24, green: 0.37, blue: 0.26), Color(red: 0.15, green: 0.24, blue: 0.17)),
            (Color(red: 0.24, green: 0.32, blue: 0.42), Color(red: 0.16, green: 0.20, blue: 0.28)),
            (Color(red: 0.42, green: 0.28, blue: 0.36), Color(red: 0.26, green: 0.17, blue: 0.23))
        ]
        let bytes = "\(key.source)\0\(key.deckID)".utf8
        let hash = bytes.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return palettes[Int(hash % UInt64(palettes.count))]
    }
}

/// 左上角 2×3 拖曳點圖示（呼應截圖 26.png）。
private struct VocabDragHandleView: View {
    @Environment(\.uiScale) private var s

    var body: some View {
        VStack(spacing: 3 * s) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 3 * s) {
                    Circle().frame(width: 2.6 * s, height: 2.6 * s)
                    Circle().frame(width: 2.6 * s, height: 2.6 * s)
                }
            }
        }
        .foregroundStyle(Color(nsColor: Theme.secondaryTextColor).opacity(0.72))
        .padding(2 * s)
    }
}

struct VocabDeckDropDelegate: DropDelegate {
    let targetKey: VocabDeckKey
    let draggingKey: () -> VocabDeckKey?
    let onPreviewMove: (VocabDeckKey, VocabDeckKey) -> Void
    let onPerformDrop: () -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        draggingKey() != nil
    }

    func dropEntered(info: DropInfo) {
        handleDropEntered()
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        draggingKey() != nil ? DropProposal(operation: .move) : DropProposal(operation: .cancel)
    }

    func performDrop(info: DropInfo) -> Bool {
        handlePerformDrop()
    }

    func dropExited(info: DropInfo) {
        // 保留 draggingKey 直到真正放下，以便在相鄰磚間順暢移動
    }

    func handleDropEntered() {
        guard let source = draggingKey(), source != targetKey else { return }
        onPreviewMove(source, targetKey)
    }

    func handlePerformDrop() -> Bool {
        onPerformDrop()
    }
}

/// 字庫牆設定彈窗：調整每輪張數（M）、每日新卡上限與自動發音。
struct VocabSettingsPopoverView: View {
    @Environment(\.uiScale) private var s
    @ObservedObject var model: VocabViewModel
    @ObservedObject var store: VocabStore

    @State private var sessionSize: Int = 15
    @State private var dailyLimit: Int = 20

    @MainActor
    static func makeAutoPlayBinding(model: VocabViewModel, store: VocabStore) -> Binding<Bool> {
        Binding(
            get: { store.settings.isAutoPlayWordEnabled },
            set: { newValue in
                guard newValue != store.settings.isAutoPlayWordEnabled else { return }
                _ = model.setAutoPlayWord(newValue)
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14 * s) {
            Text(L("字庫設定"))
                .font(InterfaceFont.swiftUIFont(size: 13.5 * s, weight: .semibold))

            HStack {
                Text(L("每輪張數"))
                    .font(InterfaceFont.swiftUIFont(size: 12.5 * s))
                Spacer(minLength: 16)
                Stepper(value: $sessionSize, in: 1...200) {
                    Text("\(sessionSize)")
                        .font(InterfaceFont.swiftUIFont(size: 12.5 * s, weight: .medium).monospacedDigit())
                        .frame(minWidth: 32, alignment: .trailing)
                }
            }

            HStack {
                Text(L("每日新卡上限"))
                    .font(InterfaceFont.swiftUIFont(size: 12.5 * s))
                Spacer(minLength: 16)
                Stepper(value: $dailyLimit, in: 0...500) {
                    Text("\(dailyLimit)")
                        .font(InterfaceFont.swiftUIFont(size: 12.5 * s, weight: .medium).monospacedDigit())
                        .frame(minWidth: 32, alignment: .trailing)
                }
            }

            HStack {
                Text(L("自動發音"))
                    .font(InterfaceFont.swiftUIFont(size: 12.5 * s))
                Spacer(minLength: 16)
                Toggle(L("自動發音"), isOn: Self.makeAutoPlayBinding(model: model, store: store))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
        }
        .padding(16 * s)
        .frame(minWidth: 230 * s)
        .onAppear {
            sessionSize = store.settings.sessionSize
            dailyLimit = store.settings.dailyLimit
        }
        .onChange(of: sessionSize) { _, newValue in
            if newValue != store.settings.sessionSize {
                _ = model.updateSettings(sessionSize: newValue, dailyLimit: dailyLimit)
            }
        }
        .onChange(of: dailyLimit) { _, newValue in
            if newValue != store.settings.dailyLimit {
                _ = model.updateSettings(sessionSize: sessionSize, dailyLimit: newValue)
            }
        }
    }
}
