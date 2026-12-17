import AppKit
import SwiftUI

// MARK: - 時間軸資料與純邏輯

/// 右欄時鐘分頁時間軸的一條刻度（對應聊天網頁 DOM 的一個 `.turn.user` 或 `.turn.assistant`）。
struct TimelineTurn: Identifiable, Equatable {
    enum Role: String, Equatable {
        case user
        case assistant
    }

    let id: String
    let role: Role
    let preview: String
    let time: String
}

/// 時間軸預覽文字清理（純邏輯，與 chat.js 保持同一套剝標記與截斷規則）。
enum TimelinePreview {
    static let maxLength = 40

    private static let patterns: [NSRegularExpression] = [
        #"〔codenv 引用〕[\s\S]*?〔codenv 引用結束〕"#,
        #"(?:\n\n|^|\s)〔codenv (?:引用|換模型|聊天室名稱|程式碼區)〕[\s\S]*$"#,
        #"〔codenv[^〕]*〕"#,
        #"⟦codenv-(?:auto-)?notice:[^\n]*?:begin⟧[\s\S]*?⟦codenv-(?:auto-)?notice:[^\n]*?:end⟧"#,
        #"<(bash-input|bash-stdout|bash-stderr|system-reminder|local-command-caveat|task-notification|command-name|command-args|local-command-stdout)>[\s\S]*?</\1>"#,
        #"</?(?:bash-input|bash-stdout|bash-stderr|system-reminder|local-command-caveat|task-notification|command-name|command-args|local-command-stdout)>"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static let whitespaceRegex = try? NSRegularExpression(pattern: #"\s+"#)

    static func sanitize(_ raw: String, role: TimelineTurn.Role) -> String {
        var text = raw
        if text.contains("〔") || text.contains("⟦") || text.contains("<") {
            for regex in patterns {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
            }
        }
        if let ws = whitespaceRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = ws.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            return role == .assistant ? L("（執行工具）") : ""
        }
        if text.count > maxLength {
            return String(text.prefix(maxLength - 1)) + "…"
        }
        return text
    }
}

/// 時間軸刻度排版與點擊／滑過 `y → index` 換算（純邏輯）。
struct TimelineLayout: Equatable {
    static let defaultMinSpacing: CGFloat = 5
    static let defaultMaxSpacing: CGFloat = 18
    static let defaultVerticalPadding: CGFloat = 12

    let count: Int
    let availableHeight: CGFloat
    let minSpacing: CGFloat
    let maxSpacing: CGFloat
    let verticalPadding: CGFloat
    let spacing: CGFloat
    let contentHeight: CGFloat
    let needsScroll: Bool

    static func compute(
        count: Int,
        availableHeight: CGFloat,
        minSpacing: CGFloat = defaultMinSpacing,
        maxSpacing: CGFloat = defaultMaxSpacing,
        verticalPadding: CGFloat = defaultVerticalPadding
    ) -> TimelineLayout {
        let safeCount = max(0, count)
        let safeAvail = availableHeight.isFinite ? max(0, availableHeight) : 0
        let safeMin = max(1, minSpacing)
        let safeMax = max(safeMin, maxSpacing)
        let pad = max(0, verticalPadding)

        guard safeCount > 0 else {
            return TimelineLayout(
                count: 0,
                availableHeight: safeAvail,
                minSpacing: safeMin,
                maxSpacing: safeMax,
                verticalPadding: pad,
                spacing: safeMax,
                contentHeight: safeAvail,
                needsScroll: false
            )
        }
        if safeCount == 1 {
            let naturalHeight = pad * 2
            let needsScroll = safeAvail > 0 && naturalHeight > safeAvail + 0.5
            return TimelineLayout(
                count: 1,
                availableHeight: safeAvail,
                minSpacing: safeMin,
                maxSpacing: safeMax,
                verticalPadding: pad,
                spacing: safeMax,
                contentHeight: max(safeAvail, ceil(naturalHeight)),
                needsScroll: needsScroll
            )
        }

        let usable = max(0, safeAvail - pad * 2)
        let naturalSpacing = usable / CGFloat(safeCount - 1)
        let spacing = min(safeMax, max(safeMin, naturalSpacing))
        let naturalHeight = pad * 2 + CGFloat(safeCount - 1) * spacing
        let needsScroll = naturalHeight > safeAvail + 0.5
        let contentHeight = max(safeAvail, ceil(naturalHeight))

        return TimelineLayout(
            count: safeCount,
            availableHeight: safeAvail,
            minSpacing: safeMin,
            maxSpacing: safeMax,
            verticalPadding: pad,
            spacing: spacing,
            contentHeight: contentHeight,
            needsScroll: needsScroll
        )
    }

    func centerY(for index: Int) -> CGFloat {
        verticalPadding + CGFloat(index) * spacing
    }

    /// 將時間軸座標 `y` 對應到最接近的刻度索引；超出刻度範圍回傳 `nil`。
    func index(at y: CGFloat) -> Int? {
        guard count > 0, y.isFinite else { return nil }
        let firstY = verticalPadding
        if count == 1 {
            let half = max(spacing * 0.5, 14)
            return abs(y - firstY) <= half ? 0 : nil
        }
        let lastY = verticalPadding + CGFloat(count - 1) * spacing
        let slack = max(spacing * 0.5, 12)
        guard y >= firstY - slack, y <= lastY + slack else { return nil }
        let raw = Int(((y - firstY) / spacing).rounded())
        return max(0, min(count - 1, raw))
    }

    /// 計算懸浮預覽卡在可視區域內的頂端 y，避免超出上下緣被裁切。
    static func hoverCardTopY(
        viewportY: CGFloat,
        viewportHeight: CGFloat,
        cardHeight: CGFloat,
        padding: CGFloat = 6
    ) -> CGFloat {
        guard viewportHeight > 0, viewportY.isFinite else { return padding }
        let maxTop = max(padding, viewportHeight - cardHeight - padding)
        let ideal = viewportY - cardHeight * 0.5
        return min(maxTop, max(padding, ideal))
    }
}

/// 單一 `ChatPane` 的時間軸狀態（以 chat.js DOM 回報為唯一真相）。
final class ChatTimelineState: ObservableObject {
    enum ChangeKind: String {
        case replace, prepend, append, update
    }

    @Published private(set) var items: [TimelineTurn] = []
    @Published private(set) var activeID: String? = nil
    @Published private(set) var hasMore = false
    @Published private(set) var loadingOlder = false
    @Published private(set) var isNoAI = false
    @Published private(set) var scrollRevision: UInt64 = 0
    private(set) var lastChangeKind: ChangeKind = .replace

    private struct CachedPreview {
        let role: TimelineTurn.Role
        let rawPreview: String
        let sanitized: String
    }

    private var previewCache: [String: CachedPreview] = [:]
    var sanitizePreview: (String, TimelineTurn.Role) -> String = TimelinePreview.sanitize

    var activeIndex: Int? {
        guard let activeID else { return nil }
        return items.firstIndex { $0.id == activeID }
    }

    func applySnapshot(
        rawItems: [[String: Any]],
        hasMore: Bool,
        activeID rawActiveID: String?,
        change: ChangeKind = .update
    ) {
        var seen = Set<String>()
        var parsed: [TimelineTurn] = []
        parsed.reserveCapacity(rawItems.count)
        var nextCache: [String: CachedPreview] = Dictionary(minimumCapacity: rawItems.count)
        for item in rawItems {
            guard let id = item["id"] as? String, !id.isEmpty,
                  let roleStr = item["role"] as? String,
                  let role = TimelineTurn.Role(rawValue: roleStr),
                  seen.insert(id).inserted else { continue }
            let rawPreview = item["preview"] as? String ?? ""
            let preview: String
            if let cached = previewCache[id],
               cached.role == role,
               cached.rawPreview == rawPreview {
                preview = cached.sanitized
            } else {
                preview = sanitizePreview(rawPreview, role)
            }
            nextCache[id] = CachedPreview(role: role, rawPreview: rawPreview, sanitized: preview)
            let time = (item["time"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            parsed.append(TimelineTurn(id: id, role: role, preview: preview, time: time))
        }
        previewCache = nextCache

        let resolvedActive: String? = {
            if let raw = rawActiveID, !raw.isEmpty, parsed.contains(where: { $0.id == raw }) { return raw }
            if let cur = activeID, parsed.contains(where: { $0.id == cur }) { return cur }
            return parsed.last?.id
        }()

        let itemsChanged = parsed != items
        if itemsChanged { items = parsed }
        if self.hasMore != hasMore { self.hasMore = hasMore }
        if self.activeID != resolvedActive { self.activeID = resolvedActive }
        if change == .replace || change == .prepend || change == .append {
            lastChangeKind = change
            scrollRevision &+= 1
        }
    }

    func setActiveID(_ rawID: String?) {
        let next: String?
        if let rawID, !rawID.isEmpty, items.contains(where: { $0.id == rawID }) {
            next = rawID
        } else if items.isEmpty {
            next = nil
        } else {
            return
        }
        if activeID != next { activeID = next }
    }

    func setLoadingOlder(_ loading: Bool) {
        if loadingOlder != loading { loadingOlder = loading }
    }

    func setNoAI(_ noAI: Bool) {
        if isNoAI != noAI { isNoAI = noAI }
    }

    func reset() {
        let hadData = !items.isEmpty || activeID != nil || hasMore || loadingOlder
        previewCache.removeAll()
        if !items.isEmpty { items = [] }
        if activeID != nil { activeID = nil }
        if hasMore { hasMore = false }
        if loadingOlder { loadingOlder = false }
        if hadData {
            lastChangeKind = .replace
            scrollRevision &+= 1
        }
    }
}

// MARK: - 單一 NSView 刻度畫布（零大量子 View，支援即時 hover 預覽與捲動）

private final class TimelineTrackNSView: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    var items: [TimelineTurn] = []
    var activeIndex: Int?
    var layout: TimelineLayout = .compute(count: 0, availableHeight: 0)
    private(set) var hoveredIndex: Int?
    private(set) var isPointerInside = false
    var onSelect: ((Int) -> Void)?
    var onHover: ((Int?, CGFloat) -> Void)?

    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard layout.count > 0 else { return }
        let top = max(0, layout.centerY(for: 0) - 12)
        let bottom = min(bounds.height, layout.centerY(for: layout.count - 1) + 12)
        guard bottom > top else { return }
        addCursorRect(NSRect(x: 0, y: top, width: bounds.width, height: bottom - top), cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        isPointerInside = true
        updateHover(atWindowPoint: event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        isPointerInside = true
        updateHover(atWindowPoint: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        clearHover()
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if let idx = layout.index(at: local.y), idx < items.count {
            onSelect?(idx)
        }
    }

    func refreshHoverFromWindowPointer() {
        guard isPointerInside, let window else { return }
        updateHover(atWindowPoint: window.mouseLocationOutsideOfEventStream)
    }

    func clearHover() {
        if hoveredIndex != nil {
            hoveredIndex = nil
            needsDisplay = true
        }
        onHover?(nil, 0)
    }

    private func updateHover(atWindowPoint windowPoint: NSPoint) {
        let local = convert(windowPoint, from: nil)
        let idx = layout.index(at: local.y)
        let viewportY: CGFloat
        if let idx {
            let clipOriginY = enclosingScrollView?.contentView.bounds.origin.y ?? 0
            viewportY = layout.centerY(for: idx) - clipOriginY
        } else {
            viewportY = 0
        }
        if hoveredIndex != idx {
            hoveredIndex = idx
            needsDisplay = true
        }
        onHover?(idx, viewportY)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !items.isEmpty, layout.count == items.count else { return }
        let railX = bounds.width - 10
        let rightEdge = railX - 5

        // 細垂直參考軸線（沿用主題分隔線色）
        let firstY = layout.centerY(for: 0)
        let lastY = layout.centerY(for: items.count - 1)
        if items.count >= 2 {
            Theme.separatorColor(for: effectiveAppearance).withAlphaComponent(0.35).setFill()
            NSRect(x: railX - 0.5, y: firstY, width: 1, height: max(1, lastY - firstY)).fill()
        }

        // 只重繪落在 dirtyRect 內的刻度（訊息很多時 O(可見條數)）
        let pad = max(layout.spacing, 8)
        let lo = max(0, Int(floor((dirtyRect.minY - layout.verticalPadding - pad) / max(1, layout.spacing))))
        let hi = min(items.count - 1, Int(ceil((dirtyRect.maxY - layout.verticalPadding + pad) / max(1, layout.spacing))))
        guard lo <= hi else { return }

        let dense = layout.spacing <= 6
        let accent = NSColor.controlAccentColor
        let secondary = Theme.secondaryTextColor

        for i in lo...hi {
            let item = items[i]
            let isUser = item.role == .user
            let isActive = (i == activeIndex)
            let isHovered = (i == hoveredIndex)
            let cy = layout.centerY(for: i)

            // 刻度寬度：使用者短、強調色；模型長、灰色；目前位置加粗高亮
            let width: CGFloat
            if isUser {
                width = isActive ? 23 : (isHovered ? 20 : 14)
            } else {
                width = isActive ? 38 : (isHovered ? 33 : 27)
            }
            let thickness: CGFloat = isActive ? (dense ? 3.0 : 3.5) : (isHovered ? 2.5 : (dense ? 1.8 : 2.0))

            let color: NSColor
            if isUser {
                color = accent.withAlphaComponent(isActive ? 1.0 : (isHovered ? 0.95 : 0.68))
            } else if isActive {
                color = NSColor.labelColor.withAlphaComponent(0.92)
            } else {
                color = secondary.withAlphaComponent(isHovered ? 0.90 : 0.48)
            }

            let rect = NSRect(x: rightEdge - width, y: cy - thickness * 0.5, width: width, height: thickness)
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: thickness * 0.5, yRadius: thickness * 0.5).fill()

            if isActive {
                let dot: CGFloat = dense ? 4.0 : 4.5
                let dotRect = NSRect(x: railX - dot * 0.5, y: cy - dot * 0.5, width: dot, height: dot)
                accent.setFill()
                NSBezierPath(ovalIn: dotRect).fill()
            } else if isHovered {
                let dot: CGFloat = 3.0
                let dotRect = NSRect(x: railX - dot * 0.5, y: cy - dot * 0.5, width: dot, height: dot)
                accent.withAlphaComponent(0.55).setFill()
                NSBezierPath(ovalIn: dotRect).fill()
            }
        }
    }
}

private struct TimelineTrackRepresentable: NSViewRepresentable {
    let items: [TimelineTurn]
    let activeIndex: Int?
    let scrollRevision: UInt64
    let lastChangeKind: ChatTimelineState.ChangeKind
    let onSelect: (Int) -> Void
    let onHover: (Int?, CGFloat) -> Void

    final class Coordinator {
        let trackView = TimelineTrackNSView(frame: .zero)
        weak var scrollView: NSScrollView?
        var appliedScrollRevision: UInt64 = 0
        var lastActiveIndex: Int?
        var pendingScrollToBottom = true
        private var boundsObserver: NSObjectProtocol?
        private var frameObserver: NSObjectProtocol?

        func attach(to scrollView: NSScrollView) {
            self.scrollView = scrollView
            let clip = scrollView.contentView
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clip,
                queue: .main
            ) { [weak self] _ in
                self?.trackView.refreshHoverFromWindowPointer()
            }
            frameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: clip,
                queue: .main
            ) { [weak self] _ in
                self?.relayoutForViewport()
            }
        }

        deinit {
            if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
            if let frameObserver { NotificationCenter.default.removeObserver(frameObserver) }
        }

        func relayoutForViewport() {
            guard let scrollView else { return }
            let clipBounds = scrollView.contentView.bounds
            guard clipBounds.width > 0, clipBounds.height > 0 else { return }
            let prevMaxY = max(0, trackView.frame.height - clipBounds.height)
            let wasAtBottom = prevMaxY - clipBounds.origin.y <= 24

            let layout = TimelineLayout.compute(count: trackView.items.count, availableHeight: clipBounds.height)
            trackView.layout = layout
            let targetFrame = NSRect(x: 0, y: 0, width: clipBounds.width, height: layout.contentHeight)
            if trackView.frame != targetFrame {
                trackView.frame = targetFrame
                trackView.window?.invalidateCursorRects(for: trackView)
            }
            scrollView.hasVerticalScroller = layout.needsScroll
            if pendingScrollToBottom {
                pendingScrollToBottom = false
                scrollToBottom()
            } else if wasAtBottom && !trackView.isPointerInside && layout.needsScroll {
                scrollToBottom()
            }
            trackView.needsDisplay = true
        }

        func scrollToBottom() {
            guard let scrollView else { return }
            let clipHeight = scrollView.contentView.bounds.height
            let maxY = max(0, trackView.frame.height - clipHeight)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: maxY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        func ensureActiveVisible(_ idx: Int) {
            guard let scrollView, !trackView.isPointerInside, trackView.layout.needsScroll else { return }
            let clip = scrollView.contentView
            let visible = clip.bounds
            guard visible.height > 0, idx >= 0, idx < trackView.layout.count else { return }
            let y = trackView.layout.centerY(for: idx)
            let margin: CGFloat = 20
            var nextY = visible.origin.y
            if y < visible.minY + margin {
                nextY = max(0, y - margin)
            } else if y > visible.maxY - margin {
                let maxY = max(0, trackView.frame.height - visible.height)
                nextY = min(maxY, y + margin - visible.height)
            } else {
                return
            }
            clip.scroll(to: NSPoint(x: 0, y: nextY))
            scrollView.reflectScrolledClipView(clip)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let sv = NSScrollView(frame: .zero)
        sv.drawsBackground = false
        sv.borderType = .noBorder
        sv.hasHorizontalScroller = false
        sv.hasVerticalScroller = false
        sv.autohidesScrollers = true
        sv.scrollerStyle = .overlay
        sv.setAccessibilityIdentifier("rightPanelTimelineTrack")
        sv.documentView = context.coordinator.trackView
        context.coordinator.attach(to: sv)
        return sv
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let c = context.coordinator
        let track = c.trackView
        let clipBounds = scrollView.contentView.bounds
        let prevMaxY = max(0, track.frame.height - clipBounds.height)
        let wasNearBottom = clipBounds.height <= 0 || (prevMaxY - clipBounds.origin.y <= 24)

        let itemsChanged = track.items != items
        track.items = items
        track.activeIndex = activeIndex
        track.onSelect = onSelect
        track.onHover = onHover

        let layout = TimelineLayout.compute(count: items.count, availableHeight: clipBounds.height)
        track.layout = layout
        let width = max(1, clipBounds.width)
        let targetFrame = NSRect(x: 0, y: 0, width: width, height: layout.contentHeight)
        if track.frame != targetFrame {
            track.frame = targetFrame
            track.window?.invalidateCursorRects(for: track)
        }
        scrollView.hasVerticalScroller = layout.needsScroll

        if c.appliedScrollRevision != scrollRevision {
            c.appliedScrollRevision = scrollRevision
            switch lastChangeKind {
            case .replace:
                if clipBounds.height > 1 {
                    c.pendingScrollToBottom = false
                    c.scrollToBottom()
                } else {
                    c.pendingScrollToBottom = true
                }
            case .append:
                if wasNearBottom && !track.isPointerInside {
                    if clipBounds.height > 1 { c.scrollToBottom() } else { c.pendingScrollToBottom = true }
                }
            case .prepend, .update:
                break
            }
        } else if c.pendingScrollToBottom && clipBounds.height > 1 {
            c.pendingScrollToBottom = false
            c.scrollToBottom()
        }

        if c.lastActiveIndex != activeIndex {
            c.lastActiveIndex = activeIndex
            if let activeIndex { c.ensureActiveVisible(activeIndex) }
        }

        if itemsChanged {
            DispatchQueue.main.async { [weak track] in
                guard let track else { return }
                if let hovered = track.hoveredIndex, hovered >= track.items.count {
                    track.clearHover()
                } else {
                    track.refreshHoverFromWindowPointer()
                }
            }
        }
        track.needsDisplay = true
    }
}

// MARK: - 右欄時鐘分頁時間軸視圖

struct RPTimelineView: View {
    @Environment(\.uiScale) private var s
    @Environment(\.colorScheme) private var colorScheme
    let pane: ChatPane
    @ObservedObject var timeline: ChatTimelineState
    var reportingActive: Bool = true
    @State private var hoveredIndex: Int?
    @State private var hoverViewportY: CGFloat = 0

    private var shouldReportTimeline: Bool {
        reportingActive && !timeline.isNoAI && pane.codeLab?.mode != .noAI
    }

    var body: some View {
        Group {
            if timeline.isNoAI || pane.codeLab?.mode == .noAI {
                hint(L("目前沒有開啟 AI 對話"))
            } else if timeline.items.isEmpty && !timeline.hasMore {
                hint(L("這個聊天室還沒有訊息"))
            } else {
                VStack(spacing: 0) {
                    headerRow
                    if timeline.hasMore {
                        loadOlderRow
                        Divider().opacity(0.35)
                    }
                    GeometryReader { proxy in
                        ZStack(alignment: .topLeading) {
                            TimelineTrackRepresentable(
                                items: timeline.items,
                                activeIndex: timeline.activeIndex,
                                scrollRevision: timeline.scrollRevision,
                                lastChangeKind: timeline.lastChangeKind,
                                onSelect: { idx in
                                    guard idx >= 0, idx < timeline.items.count else { return }
                                    pane.scrollToTimelineTurn(timeline.items[idx].id)
                                },
                                onHover: { idx, viewportY in
                                    hoveredIndex = idx
                                    hoverViewportY = viewportY
                                }
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .accessibilityIdentifier("rightPanelTimelineTrack")

                            if let idx = hoveredIndex, idx >= 0, idx < timeline.items.count {
                                hoverPreviewCard(
                                    item: timeline.items[idx],
                                    index: idx,
                                    viewportHeight: proxy.size.height
                                )
                            }
                        }
                    }
                }
            }
        }
        .onAppear {
            pane.setTimelineReporting(shouldReportTimeline)
        }
        .onDisappear {
            pane.setTimelineReporting(false)
        }
        .onChange(of: shouldReportTimeline) { _, active in
            pane.setTimelineReporting(active)
        }
    }

    private var headerRow: some View {
        HStack(spacing: 6) {
            Text(L("時間軸 (\(timeline.items.count))"))
                .font(InterfaceFont.swiftUIFont(size: 10.5 * s, weight: .semibold))
                .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
            Spacer(minLength: 4)
            if let idx = timeline.activeIndex {
                Text("\(idx + 1) / \(timeline.items.count)")
                    .font(InterfaceFont.swiftUIFont(size: 10 * s))
                    .monospacedDigit()
                    .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 22 * s)
    }

    private var loadOlderRow: some View {
        Button {
            pane.loadOlderFromTimeline()
        } label: {
            HStack(spacing: 5) {
                if timeline.loadingOlder {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "arrow.up.circle")
                        .font(.system(size: 10.5 * s))
                }
                Text(timeline.loadingOlder ? L("載入更早的訊息…") : L("載入更早的訊息"))
                    .font(InterfaceFont.swiftUIFont(size: 10.5 * s, weight: .medium))
            }
            .foregroundStyle(Color.accentColor)
            .frame(maxWidth: .infinity)
            .frame(height: 24 * s)
            .background(Color.accentColor.opacity(0.08))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(timeline.loadingOlder)
        .accessibilityIdentifier("rightPanelTimelineLoadOlder")
    }

    private func hoverPreviewCard(item: TimelineTurn, index: Int, viewportHeight: CGFloat) -> some View {
        let estimatedCardHeight: CGFloat = 56 * s
        let topY = TimelineLayout.hoverCardTopY(
            viewportY: hoverViewportY,
            viewportHeight: viewportHeight,
            cardHeight: estimatedCardHeight
        )
        let previewText = item.preview.isEmpty
            ? (item.role == .assistant ? L("（執行工具）") : L("（無文字）"))
            : item.preview

        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(item.role == .user ? L("我") : L("AI"))
                    .font(InterfaceFont.swiftUIFont(size: 10 * s, weight: .semibold))
                    .foregroundStyle(item.role == .user ? Color.accentColor : Color(nsColor: Theme.secondaryTextColor))
                if !item.time.isEmpty {
                    Text(item.time)
                        .font(InterfaceFont.swiftUIFont(size: 10 * s))
                        .monospacedDigit()
                        .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
                Text("#\(index + 1)")
                    .font(InterfaceFont.swiftUIFont(size: 9.5 * s))
                    .monospacedDigit()
                    .foregroundStyle(Color(nsColor: Theme.secondaryTextColor).opacity(0.75))
            }
            Text(previewText)
                .font(InterfaceFont.swiftUIFont(size: 11 * s))
                .foregroundStyle(Color.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(Color(nsColor: colorScheme == .dark ? .windowBackgroundColor : .controlBackgroundColor))
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.14), radius: 5, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(Color(nsColor: Theme.separatorColor(for: NSApp.effectiveAppearance)), lineWidth: 1)
        )
        .padding(.leading, 8)
        .padding(.trailing, 56)
        .offset(y: topY)
        .allowsHitTesting(false)
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(InterfaceFont.swiftUIFont(size: 11 * s))
            .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, 10)
            .padding(.top, 16)
    }
}
