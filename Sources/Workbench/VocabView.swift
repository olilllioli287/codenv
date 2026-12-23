import AppKit
import AVFoundation
import Combine
import SwiftUI

// 單字學習專區（Vocab）：比照程式碼學習專區，左邊 Claude 聊天室、右邊原生 SwiftUI 字庫牆／學習畫面。
// 全鍵盤操作只在卡片區取得焦點（且非文字編輯器）時生效：
// Enter／Space 翻面（背面再按不動作）、← 我會了（good）／↓ 不太熟（hard）／→ 不記得（again）、
// 1 美式發音、2 英式發音、R 重播上次口音、E 送進左邊聊天室。

extension Store {
    static let vocabGroupName = "單字學習"

    /// 我們自己建立的單字學習群組（僅依明確記錄的 vocabGroupID 辨識，不以群組名稱比對）。
    var vocabGroup: ConvGroup? {
        guard let id = vocabGroupID else { return nil }
        return group(id)
    }

    func isVocabGroup(_ id: UUID) -> Bool {
        vocabGroupID == id
    }

    func isVocabGroup(_ g: ConvGroup) -> Bool {
        vocabGroupID == g.id
    }

    /// 側欄最左邊圖示列獨立專區群組（程式碼學習專區沿用舊名稱慣例；單字學習專區只認我們建立的 vocabGroupID）。
    func isSpecialAreaGroup(_ g: ConvGroup) -> Bool {
        g.name == Store.codeLabGroupName || isVocabGroup(g)
    }

    /// 群組 g 是否為我們建立的單字學習專區群組或其底下任一層子組。
    func isInVocabGroup(_ g: UUID) -> Bool {
        guard let vid = vocabGroupID else { return false }
        return isGroup(g, within: vid)
    }

    /// 群組 g 是否位於任一獨立專區群組底下；單字專區不論是否巢狀皆一律排除於總指揮與叫醒之外。
    func isInSpecialAreaGroup(_ g: UUID) -> Bool {
        if isInVocabGroup(g) { return true }
        if groups.contains(where: { $0.name == Store.codeLabGroupName && $0.parentID == nil && isGroup(g, within: $0.id) }) {
            return true
        }
        return false
    }

    /// 這段對話要不要開右側單字卡：只認明確標記（vocabConversationIDs 或隸屬 vocabGroupID），絕不靠群組名稱認單字區。
    func wantsVocab(_ c: Conversation) -> Bool {
        if vocabConversationIDs.contains(c.id) { return true }
        guard let vid = vocabGroupID else { return false }
        if c.groupID == vid { return true }
        if let g = groupOf(c), isGroup(g, within: vid) { return true }
        return false
    }

    /// 單字學習專區的非掛件對話清單。
    var vocabConversations: [Conversation] {
        conversations.filter { wantsVocab($0) && !$0.isGadget }.sorted(by: orderedBefore)
    }

    /// 確保存在我們建立的單字學習專用群組（頂層、獨立 UUID，絕不沿用使用者原本叫「單字學習」的一般群組）。
    /// 單字設定檔進入寫入保護時不建立新群組，回傳 nil。
    @discardableResult
    func ensureVocabGroup() -> ConvGroup? {
        guard !isVocabSaveProtected else { return nil }
        if let existing = vocabGroup {
            return existing
        }
        let g = ConvGroup(name: Store.vocabGroupName, parentID: nil)
        groups.append(g)
        vocabGroupID = g.id
        return g
    }

    /// 建立一筆單字學習對話並寫入明確標記（vocabGroupID＋vocabConversationIDs），不動既有同名群組。
    /// 單字設定檔進入寫入保護時拒絕建立並回傳 nil，避免聊天室無法存檔而於重開後遺失。
    @discardableResult
    func createVocabConversation(
        directory: URL = Edition.support("vocab"),
        title: String = L("單字練習")
    ) -> Conversation? {
        guard !isVocabSaveProtected, let g = ensureVocabGroup() else { return nil }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.path
        let previousSelectedProject = selectedProject
        let pid: UUID
        if let existing = projects.first(where: { $0.path == path && $0.groupID == g.id }) {
            pid = existing.id
        } else if let existing = projects.first(where: { $0.path == path }) {
            pid = existing.id
        } else {
            let name = String((path as NSString).lastPathComponent.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            let created = Project(name: name, path: path, groupID: g.id)
            projects.append(created)
            pid = created.id
        }
        let c = createConversation(in: pid, draft: true)
        if let previousSelectedProject, previousSelectedProject != pid {
            selectedProject = previousSelectedProject
        }
        vocabConversationIDs.insert(c.id)
        move(c.id, toGroup: g.id)
        rename(c.id, to: title, byUser: false)
        return conversation(c.id) ?? c
    }
}

extension MainWindowController {
    /// 開一個新的單字學習聊天室（左邊 Claude、右邊單字卡），放在 vocab 專用目錄與我們建立的單字學習群組。
    func newVocabConversation() {
        guard !store.isVocabSaveProtected else {
            if let message = store.vocabSaveProtectionMessage {
                _ = store.onSaveProblem?(message)
            }
            return
        }
        guard let c = store.createVocabConversation(directory: Edition.support("vocab"), title: L("單字練習")) else { return }
        store.show(c.id)
    }

    /// 點側欄單字學習圖示切進 vocab 區：如果這一區還沒有打開任何格子，自動開現有或新建一個單字對話（受保護時只顯示提示、不新建）。
    func openVocabArea() {
        store.switchArea(Store.vocabArea)
        guard store.currentWindow?.root == nil else { return }
        if let existing = store.vocabConversations.first(where: { !store.isArchived($0) && !$0.isBrowser }) {
            store.show(existing.id)
        } else if !store.isVocabSaveProtected {
            newVocabConversation()
        }
    }
}

/// vocab-state.json 寫入保護提示：用於單字區側欄（compact）與主窗格空畫面。
struct VocabSaveProtectionNoticeView: View {
    @Environment(\.uiScale) private var s
    let message: String
    var compact: Bool = false

    var body: some View {
        if compact {
            VStack(alignment: .leading, spacing: 6 * s) {
                Label {
                    Text(L("單字區設定檔保護中"))
                        .font(InterfaceFont.swiftUIFont(size: 12.5 * s, weight: .semibold))
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12 * s))
                        .foregroundStyle(Color.orange)
                }
                Text(message)
                    .font(InterfaceFont.swiftUIFont(size: 11.5 * s))
                    .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(10 * s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.35), lineWidth: 1))
        } else {
            VStack(spacing: 12 * s) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 32 * s))
                    .foregroundStyle(Color.orange)
                Text(L("單字區設定檔保護中"))
                    .font(InterfaceFont.swiftUIFont(size: 17 * s, weight: .semibold))
                Text(message)
                    .font(InterfaceFont.swiftUIFont(size: 13 * s))
                    .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(28 * s)
            .frame(maxWidth: 500)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.orange.opacity(0.35), lineWidth: 1))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        }
    }
}

/// AppKit 包裝：在單字區寫入保護且目前 Window 為空時，取代「新增聊天室」空格子顯示保護提示。
@MainActor
final class VocabSaveProtectionHostView: NSView {
    private let hosting: NSHostingView<AnyView>
    private var message: String

    init(message: String) {
        self.message = message
        self.hosting = NSHostingView(rootView: AnyView(Scaled { VocabSaveProtectionNoticeView(message: message, compact: false) }))
        super.init(frame: .zero)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: trailingAnchor),
            hosting.topAnchor.constraint(equalTo: topAnchor),
            hosting.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(message: String) {
        guard self.message != message else { return }
        self.message = message
        hosting.rootView = AnyView(Scaled { VocabSaveProtectionNoticeView(message: message, compact: false) })
    }
}

enum VocabAccent: String, Equatable {
    case us
    case uk

    var speechLanguage: String {
        switch self {
        case .us: return "en-US"
        case .uk: return "en-GB"
        }
    }
}

/// 單字發音介面：正式執行用本機音檔或系統 TTS，測試時可注入假實作驗證呼叫路徑與語言。
@MainActor
protocol VocabAudioPlaying: AnyObject {
    func playFile(_ url: URL)
    func speak(_ text: String, language: String)
    func stop()
}

extension VocabAudioPlaying {
    func speak(_ text: String) {
        speak(text, language: "en-US")
    }
}

@MainActor
final class SystemVocabAudioPlayer: NSObject, VocabAudioPlaying {
    private var player: AVAudioPlayer?
    private let synthesizer = AVSpeechSynthesizer()

    func playFile(_ url: URL) {
        stop()
        do {
            let audio = try AVAudioPlayer(contentsOf: url)
            audio.prepareToPlay()
            player = audio
            audio.play()
        } catch {
            NSSound(contentsOf: url, byReference: true)?.play()
        }
    }

    func speak(_ text: String, language: String) {
        stop()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: language)
        synthesizer.speak(utterance)
    }

    func stop() {
        player?.stop()
        player = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }
}

/// 目標單字在例句中的加粗底線高亮工具。
enum VocabTextHighlight {
    static func matchRanges(in sentence: String, targetWord: String) -> [Range<String.Index>] {
        let trimmed = targetWord.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !sentence.isEmpty else { return [] }
        let escaped = NSRegularExpression.escapedPattern(for: trimmed)
        let exactPattern = "\\b\(escaped)\\b"
        let exact = findRanges(pattern: exactPattern, in: sentence)
        if !exact.isEmpty { return exact }

        // 若原形未直接命中且為單一英文字，嘗試常見屈折變化（複數／時態）
        let isSimpleEnglish = trimmed.count >= 3 && trimmed.unicodeScalars.allSatisfy {
            ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122)
        }
        guard isSimpleEnglish else { return [] }
        var stemVariants: [String] = ["\(escaped)(?:s|es|ed|ing|d|er|est)"]
        if trimmed.lowercased().hasSuffix("e"), trimmed.count >= 4 {
            let dropE = NSRegularExpression.escapedPattern(for: String(trimmed.dropLast()))
            stemVariants.append("\(dropE)(?:ing|ed|er|est)")
        } else if trimmed.lowercased().hasSuffix("y"), trimmed.count >= 4 {
            let dropY = NSRegularExpression.escapedPattern(for: String(trimmed.dropLast()))
            stemVariants.append("\(dropY)(?:ies|ied|ier|iest)")
        }
        let pattern = "\\b(?:\(stemVariants.joined(separator: "|")))\\b"
        return findRanges(pattern: pattern, in: sentence)
    }

    static func attributedExample(_ sentence: String, targetWord: String, fontSize: CGFloat) -> AttributedString {
        var attributed = AttributedString(sentence)
        attributed.font = InterfaceFont.swiftUIFont(size: fontSize)
        for range in matchRanges(in: sentence, targetWord: targetWord) {
            if let attrRange = Range(range, in: attributed) {
                attributed[attrRange].font = InterfaceFont.swiftUIFont(size: fontSize, weight: .bold)
                attributed[attrRange].underlineStyle = .single
            }
        }
        return attributed
    }

    private static func findRanges(pattern: String, in text: String) -> [Range<String.Index>] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, options: [], range: nsRange).compactMap {
            Range($0.range, in: text)
        }
    }
}

@MainActor
final class VocabViewModel: ObservableObject {
    let store: VocabStore
    private let audio: VocabAudioPlaying
    private let writeProtectionReasonProvider: (() -> String?)?
    var onAskAI: ((String) -> Bool)?
    var onRevealAdapters: ((URL) -> Void)?
    var canAutoPlay: (() -> Bool)?

    // 字庫牆狀態
    @Published private(set) var visibleDecks: [VocabDeck] = []
    @Published private(set) var deckProgress: [VocabDeckKey: Double] = [:]
    @Published private(set) var wallNotice: String?
    @Published private(set) var draggingDeckKey: VocabDeckKey?

    // 學習畫面狀態
    @Published private(set) var activeDeckKey: VocabDeckKey?
    @Published private(set) var activeDeckName: String?
    @Published private(set) var sessionItems: [VocabItem] = []
    @Published private(set) var sessionTotal = 0
    @Published private(set) var sessionIndex = 0
    @Published private(set) var isFlipped = false
    @Published private(set) var selectedAccent: VocabAccent = .us
    @Published var isCardFocused = false
    @Published var noteDraft = ""

    // 共用狀態
    @Published private(set) var availableAdapters: [String] = []
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?

    private struct CardStateSnapshot: Equatable {
        let state: VocabSRS?
    }

    private struct UnsavedNoteDraft: Equatable {
        let text: String
        let baseline: String
    }

    private var currentCardState: VocabSRS?
    private var sessionStateSnapshots: [VocabKey: CardStateSnapshot] = [:]
    private var unsavedNoteDrafts: [VocabKey: UnsavedNoteDraft] = [:]
    private var syncedNote = ""
    private var isRatingLocally = false
    private var wallNeedsRefresh = true
    private var previewDeckOrder: [VocabDeckKey]?
    private var coverCache: [URL: NSImage] = [:]
    private var bag: Set<AnyCancellable> = []

    var isStudying: Bool { activeDeckKey != nil && currentItem != nil }
    var currentItem: VocabItem? {
        guard activeDeckKey != nil, sessionItems.indices.contains(sessionIndex) else { return nil }
        return sessionItems[sessionIndex]
    }
    var displayIndex: Int {
        guard sessionTotal > 0 else { return 0 }
        return min(sessionIndex + 1, sessionTotal)
    }
    var remainingCount: Int {
        guard activeDeckKey != nil else { return 0 }
        return max(0, sessionItems.count - sessionIndex)
    }
    var isAutoPlayWordEnabled: Bool { store.settings.isAutoPlayWordEnabled }
    var progressLocked: Bool { store.progressLocked }
    var loadErrors: [VocabError] { store.loadErrors }
    var adaptersPath: String { store.adaptersDirectory.path }
    var emptyAdaptersNotice: String { L("還沒有外部來源，把程式放在 \(adaptersPath)") }
    var writeProtectionReason: String? { writeProtectionReasonProvider?() }
    var isSyncing: Bool { store.isSyncing }

    var syncDisabledReason: String? {
        if let reason = writeProtectionReason {
            return reason
        }
        if store.loadErrors.contains(.corrupt("decks.json")) {
            return VocabError.corrupt("decks.json").localizedDescription
        }
        return nil
    }

    var isSyncMenuDisabled: Bool {
        isSyncing || syncDisabledReason != nil
    }

    var isSyncLockedNotice: Bool {
        switch store.syncState {
        case .succeeded:
            return store.progressLocked
        case .failed(_, .locked):
            return true
        default:
            return false
        }
    }

    var syncProgressText: String? {
        guard case .syncing(let name) = store.syncState else { return nil }
        return L("正在同步 \(name)…")
    }

    var syncStatusText: String? {
        switch store.syncState {
        case .succeeded(let result):
            let time = store.formattedSyncTime(result.completedAt)
            let base = L("已同步 \(result.cardCount) 張／\(result.deckCount) 個字庫（\(time)）")
            if store.progressLocked {
                return "\(base) · \(L("字庫已更新，但進度檔鎖定，熟練度預填未套用"))"
            }
            return base
        case .failed(_, .locked):
            return L("字庫已更新，但進度檔鎖定，熟練度預填未套用")
        default:
            return nil
        }
    }

    var syncErrorMessage: String? {
        guard case .failed(_, let error) = store.syncState else { return nil }
        if error == .locked { return nil }
        return error.localizedDescription
    }

    var syncMenuTooltip: String {
        if let progress = syncProgressText { return progress }
        if let reason = syncDisabledReason { return reason }
        return L("從外部來源同步單字字庫")
    }

    init(
        store: VocabStore,
        audio: VocabAudioPlaying? = nil,
        onAskAI: ((String) -> Bool)? = nil,
        writeProtectionReason: (() -> String?)? = nil,
        onRevealAdapters: ((URL) -> Void)? = nil,
        canAutoPlay: (() -> Bool)? = nil
    ) {
        self.store = store
        self.audio = audio ?? SystemVocabAudioPlayer()
        self.onAskAI = onAskAI
        self.writeProtectionReasonProvider = writeProtectionReason
        self.onRevealAdapters = onRevealAdapters
        self.canAutoPlay = canAutoPlay
        refreshWall()
        refreshAdapters()
        store.stateDidChange
            .sink { [weak self] _ in self?.handleStoreChange() }
            .store(in: &bag)
        store.$syncState
            .dropFirst()
            .sink { [weak self] state in
                guard let self else { return }
                switch state {
                case .succeeded, .failed(_, .locked):
                    self.coverCache.removeAll()
                default:
                    break
                }
                self.objectWillChange.send()
            }
            .store(in: &bag)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshAdapters() }
            .store(in: &bag)
    }

    func refreshAdapters() {
        let next = store.availableAdapters()
        if next != availableAdapters {
            availableAdapters = next
        }
    }

    private func applyPreviewOrder(to decks: [VocabDeck]) -> [VocabDeck] {
        guard let previewDeckOrder else { return decks }
        let byKey = Dictionary(uniqueKeysWithValues: decks.map { ($0.key, $0) })
        var ordered: [VocabDeck] = []
        ordered.reserveCapacity(decks.count)
        var seen = Set<VocabDeckKey>()
        for key in previewDeckOrder {
            if let deck = byKey[key], seen.insert(key).inserted {
                ordered.append(deck)
            }
        }
        for deck in decks where seen.insert(deck.key).inserted {
            ordered.append(deck)
        }
        return ordered
    }

    func refreshWall() {
        let decks = applyPreviewOrder(to: store.visibleDecks)
        var percents: [VocabDeckKey: Double] = [:]
        percents.reserveCapacity(decks.count)
        for deck in decks {
            percents[deck.key] = store.progressPercent(for: deck)
        }
        visibleDecks = decks
        deckProgress = percents
        wallNeedsRefresh = false
    }

    func progressPercent(for deck: VocabDeck) -> Double {
        deckProgress[deck.key] ?? store.progressPercent(for: deck)
    }

    func coverImage(for deck: VocabDeck) -> NSImage? {
        guard let url = store.cacheURL(deck.cover, source: deck.source) else { return nil }
        if let cached = coverCache[url] { return cached }
        guard let image = NSImage(contentsOf: url) else { return nil }
        coverCache[url] = image
        return image
    }

    func clearWallNotice() {
        wallNotice = nil
    }

    @discardableResult
    func enterDeck(_ deck: VocabDeck) -> Bool {
        cancelDeckDrag()
        audio.stop()
        statusMessage = nil
        wallNotice = nil
        let session = store.session(for: deck)
        guard !session.items.isEmpty else {
            activeDeckKey = nil
            activeDeckName = nil
            sessionItems = []
            sessionTotal = 0
            sessionIndex = 0
            sessionStateSnapshots = [:]
            isFlipped = false
            currentCardState = nil
            pruneAllStaleUnsavedDrafts()
            if unsavedNoteDrafts.isEmpty {
                errorMessage = nil
                noteDraft = ""
                syncedNote = ""
            }
            wallNotice = session.dailyLimitReached
                ? L("今天的新字額度用完了（可在設定調整）")
                : L("今天這本學完了")
            if wallNeedsRefresh { refreshWall() }
            return false
        }
        activeDeckKey = deck.key
        activeDeckName = deck.name
        sessionItems = session.items
        sessionTotal = session.items.count
        sessionIndex = 0
        sessionStateSnapshots = Dictionary(
            uniqueKeysWithValues: session.items.map { ($0.id, CardStateSnapshot(state: store.progress[$0.id]?.state)) }
        )
        syncCurrentCardSnapshot(resetFlip: true)
        if let first = currentItem, unsavedNoteDrafts[first.id] == nil {
            errorMessage = nil
        }
        autoPlayCurrentWordIfNeeded()
        return true
    }

    func exitDeck() {
        audio.stop()
        var preservedDraft: String?
        if let item = currentItem {
            let hasUnsaved = noteDraft != syncedNote || unsavedNoteDrafts[item.id] != nil
            if hasUnsaved, !saveNote() {
                preservedDraft = noteDraft
            }
        }
        activeDeckKey = nil
        activeDeckName = nil
        sessionItems = []
        sessionTotal = 0
        sessionIndex = 0
        sessionStateSnapshots = [:]
        isFlipped = false
        currentCardState = nil
        if let preservedDraft {
            noteDraft = preservedDraft
            syncedNote = ""
        } else {
            noteDraft = ""
            syncedNote = ""
        }
        statusMessage = nil
        refreshWall()
    }

    func beginDeckDrag(_ sourceKey: VocabDeckKey) {
        if draggingDeckKey != nil || previewDeckOrder != nil {
            cancelDeckDrag()
        }
        guard visibleDecks.contains(where: { $0.key == sourceKey }) else { return }
        draggingDeckKey = sourceKey
        previewDeckOrder = visibleDecks.map(\.key)
    }

    @discardableResult
    func previewMoveDeck(from sourceKey: VocabDeckKey, to targetKey: VocabDeckKey) -> Bool {
        guard sourceKey != targetKey else { return false }
        if draggingDeckKey == nil || previewDeckOrder == nil {
            beginDeckDrag(sourceKey)
        }
        guard var currentVisibleKeys = previewDeckOrder,
              let fromIndex = currentVisibleKeys.firstIndex(of: sourceKey),
              let toIndex = currentVisibleKeys.firstIndex(of: targetKey) else {
            return false
        }
        let moved = currentVisibleKeys.remove(at: fromIndex)
        currentVisibleKeys.insert(moved, at: toIndex)
        previewDeckOrder = currentVisibleKeys
        visibleDecks = applyPreviewOrder(to: store.visibleDecks)
        return true
    }

    @discardableResult
    func commitDeckDrag() -> Bool {
        guard draggingDeckKey != nil || previewDeckOrder != nil else { return false }
        let finalOrder = previewDeckOrder
        draggingDeckKey = nil
        previewDeckOrder = nil
        guard let finalOrder else {
            refreshWall()
            return false
        }
        let persistedVisibleKeys = store.visibleDecks.map(\.key)
        guard finalOrder != persistedVisibleKeys else {
            refreshWall()
            return true
        }
        let visibleSet = Set(finalOrder)
        let hiddenTail = store.settings.deckOrder.filter { !visibleSet.contains($0) }
        var nextSettings = store.settings
        nextSettings.deckOrder = finalOrder + hiddenTail
        do {
            try store.saveSettings(nextSettings)
            errorMessage = nil
            refreshWall()
            return true
        } catch {
            errorMessage = error.localizedDescription
            refreshWall()
            return false
        }
    }

    func cancelDeckDrag() {
        guard draggingDeckKey != nil || previewDeckOrder != nil else { return }
        draggingDeckKey = nil
        previewDeckOrder = nil
        refreshWall()
    }

    @discardableResult
    func moveDeck(from sourceKey: VocabDeckKey, to targetKey: VocabDeckKey) -> Bool {
        guard sourceKey != targetKey else { return false }
        beginDeckDrag(sourceKey)
        guard previewMoveDeck(from: sourceKey, to: targetKey) else {
            cancelDeckDrag()
            return false
        }
        return commitDeckDrag()
    }

    @discardableResult
    func updateSettings(sessionSize: Int, dailyLimit: Int, autoPlayWord: Bool? = nil) -> Bool {
        cancelDeckDrag()
        var next = store.settings
        next.sessionSize = max(1, sessionSize)
        next.dailyLimit = max(0, dailyLimit)
        if let autoPlayWord {
            next.autoPlayWord = autoPlayWord
        }
        do {
            try store.saveSettings(next)
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func setAutoPlayWord(_ enabled: Bool) -> Bool {
        updateSettings(
            sessionSize: store.settings.sessionSize,
            dailyLimit: store.settings.dailyLimit,
            autoPlayWord: enabled
        )
    }

    @discardableResult
    func sync(name: String) -> Task<Void, Never>? {
        cancelDeckDrag()
        guard !isSyncMenuDisabled else { return nil }
        errorMessage = nil
        return store.startSync(name: name)
    }

    func revealAdaptersFolder() {
        let dir = store.adaptersDirectory
        if let onRevealAdapters {
            onRevealAdapters(dir)
            return
        }
        if writeProtectionReason == nil {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let target = FileManager.default.fileExists(atPath: dir.path) ? dir : store.root
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    private func hasProgressChangedSinceSessionStart(for key: VocabKey) -> Bool {
        let latestState = store.progress[key]?.state
        if let snapshot = sessionStateSnapshots[key] {
            return latestState != snapshot.state
        }
        return latestState != currentCardState
    }

    private func cardExistsInStore(_ key: VocabKey) -> Bool {
        store.visibleDecks.contains { deck in
            deck.source == key.source && deck.id == key.deckID && deck.cards.contains { $0.id == key.cardID }
        }
    }

    private func pruneAllStaleUnsavedDrafts() {
        guard !unsavedNoteDrafts.isEmpty else { return }
        for (key, pending) in unsavedNoteDrafts {
            let latestNote = store.progress[key]?.note ?? ""
            if latestNote != pending.baseline {
                unsavedNoteDrafts.removeValue(forKey: key)
            }
        }
    }

    private func handleStoreChange() {
        guard !isRatingLocally else {
            wallNeedsRefresh = true
            return
        }
        guard let deckKey = activeDeckKey else {
            pruneAllStaleUnsavedDrafts()
            if unsavedNoteDrafts.isEmpty {
                noteDraft = ""
            }
            refreshWall()
            return
        }
        wallNeedsRefresh = true
        guard let deck = store.visibleDecks.first(where: { $0.key == deckKey }) else {
            exitDeck()
            return
        }
        activeDeckName = deck.name
        let previousCurrent = currentItem
        let cardMap = Dictionary(uniqueKeysWithValues: deck.cards.map { ($0.id, $0) })

        // 過濾並更新目前卡與後續佇列：同步後已不在字庫的卡立即移出佇列
        var keptRemaining: [VocabItem] = []
        keptRemaining.reserveCapacity(max(0, sessionItems.count - sessionIndex))
        for idx in sessionIndex..<sessionItems.count {
            let item = sessionItems[idx]
            if let updated = cardMap[item.card.id] {
                keptRemaining.append(VocabItem(id: item.id, card: updated))
            } else {
                sessionStateSnapshots.removeValue(forKey: item.id)
            }
        }
        if sessionIndex <= sessionItems.count {
            sessionItems = Array(sessionItems.prefix(sessionIndex)) + keptRemaining
        } else {
            sessionItems = keptRemaining
            sessionIndex = 0
        }
        sessionTotal = sessionItems.count

        // 若目前卡已被同步移除，保留未存草稿並立即切到下一張存活卡或結束畫面
        if let previousCurrent, cardMap[previousCurrent.card.id] == nil {
            let latestNote = store.progress[previousCurrent.id]?.note ?? ""
            if let pending = unsavedNoteDrafts[previousCurrent.id],
               noteDraft == pending.text,
               latestNote != pending.baseline {
                unsavedNoteDrafts.removeValue(forKey: previousCurrent.id)
            } else if noteDraft != syncedNote || unsavedNoteDrafts[previousCurrent.id] != nil {
                let baseline = unsavedNoteDrafts[previousCurrent.id]?.baseline ?? latestNote
                unsavedNoteDrafts[previousCurrent.id] = UnsavedNoteDraft(text: noteDraft, baseline: baseline)
            }
            advanceToNextValidCard(from: sessionIndex, deck: deck)
            return
        }

        guard let current = currentItem else {
            finishSession(for: deck)
            return
        }
        let latestProgress = store.progress[current.id]
        let latestNote = latestProgress?.note ?? ""
        if hasProgressChangedSinceSessionStart(for: current.id) {
            // 另一面板已評分此卡：若有未存草稿先補存（失敗則保留並顯示錯誤），再前進防止重複計分
            if noteDraft != syncedNote || unsavedNoteDrafts[current.id] != nil {
                _ = saveNote()
            }
            advanceToNextValidCard(from: sessionIndex, deck: deck)
        } else if let pending = unsavedNoteDrafts[current.id] {
            if latestNote == noteDraft {
                syncedNote = latestNote
                unsavedNoteDrafts.removeValue(forKey: current.id)
            } else if latestNote != pending.baseline, noteDraft == pending.text {
                unsavedNoteDrafts.removeValue(forKey: current.id)
                syncedNote = latestNote
                noteDraft = latestNote
                errorMessage = nil
            }
        } else if noteDraft == syncedNote, latestNote != syncedNote {
            noteDraft = latestNote
            syncedNote = latestNote
        }
    }

    private func syncCurrentCardSnapshot(resetFlip: Bool) {
        if let item = currentItem {
            let latest = store.progress[item.id]
            currentCardState = sessionStateSnapshots[item.id]?.state ?? latest?.state
            let savedNote = latest?.note ?? ""
            syncedNote = savedNote
            if let pending = unsavedNoteDrafts[item.id] {
                if savedNote == pending.baseline {
                    noteDraft = pending.text
                } else {
                    unsavedNoteDrafts.removeValue(forKey: item.id)
                    noteDraft = savedNote
                }
            } else {
                noteDraft = savedNote
            }
        } else {
            currentCardState = nil
            noteDraft = ""
            syncedNote = ""
        }
        if resetFlip {
            isFlipped = false
        }
    }

    private func advanceToNextValidCard(
        from startIndex: Int,
        deck: VocabDeck?,
        forceRemoveAtStart: Bool = false,
        shouldAutoPlay: Bool = false
    ) {
        audio.stop()
        let index = startIndex
        if forceRemoveAtStart, sessionItems.indices.contains(index) {
            let removed = sessionItems.remove(at: index)
            sessionStateSnapshots.removeValue(forKey: removed.id)
        }
        let cardMap: [String: VocabCard]? = deck.map {
            Dictionary(uniqueKeysWithValues: $0.cards.map { ($0.id, $0) })
        }
        while index < sessionItems.count {
            let candidate = sessionItems[index]
            let stillInDeck = cardMap?[candidate.card.id] != nil
            let unchanged = !hasProgressChangedSinceSessionStart(for: candidate.id)
            if stillInDeck && unchanged {
                if let updated = cardMap?[candidate.card.id] {
                    sessionItems[index] = VocabItem(id: candidate.id, card: updated)
                }
                break
            }
            sessionItems.remove(at: index)
            sessionStateSnapshots.removeValue(forKey: candidate.id)
        }
        sessionTotal = sessionItems.count
        sessionIndex = index
        if sessionItems.indices.contains(sessionIndex) {
            syncCurrentCardSnapshot(resetFlip: true)
            statusMessage = nil
            if shouldAutoPlay {
                autoPlayCurrentWordIfNeeded()
            }
        } else {
            finishSession(for: deck)
        }
    }

    private func finishSession(for deck: VocabDeck?) {
        let completedTotal = sessionIndex
        let nextNotice: String?
        if let deck {
            let remaining = store.session(for: deck)
            if remaining.items.isEmpty {
                nextNotice = remaining.dailyLimitReached
                    ? L("今天的新字額度用完了（可在設定調整）")
                    : L("今天這本學完了")
            } else if completedTotal > 0 {
                nextNotice = L("已完成這輪 \(completedTotal) 張")
            } else {
                nextNotice = nil
            }
        } else {
            nextNotice = L("今天這本學完了")
        }
        audio.stop()
        activeDeckKey = nil
        activeDeckName = nil
        sessionItems = []
        sessionTotal = 0
        sessionIndex = 0
        sessionStateSnapshots = [:]
        isFlipped = false
        currentCardState = nil
        noteDraft = ""
        syncedNote = ""
        statusMessage = nil
        wallNotice = nextNotice
        refreshWall()
    }

    func flipToBack() {
        guard currentItem != nil, !isFlipped else { return }
        isFlipped = true
        statusMessage = nil
    }

    @discardableResult
    func rate(_ rating: VocabRating) -> Bool {
        guard let deckKey = activeDeckKey, isFlipped, let item = currentItem else { return false }
        let currentDeck = store.visibleDecks.first(where: { $0.key == deckKey })
        guard cardExistsInStore(item.id) else {
            errorMessage = VocabError.cardNotFound.localizedDescription
            advanceToNextValidCard(from: sessionIndex, deck: currentDeck, forceRemoveAtStart: true)
            return false
        }
        guard !hasProgressChangedSinceSessionStart(for: item.id) else {
            if noteDraft != syncedNote || unsavedNoteDrafts[item.id] != nil {
                _ = saveNote()
            }
            advanceToNextValidCard(from: sessionIndex, deck: currentDeck, forceRemoveAtStart: true)
            return false
        }
        errorMessage = nil
        statusMessage = nil
        if noteDraft != syncedNote || unsavedNoteDrafts[item.id] != nil {
            let saved = store.progress[item.id]?.note ?? ""
            if let pending = unsavedNoteDrafts[item.id],
               noteDraft == pending.text,
               saved != pending.baseline {
                unsavedNoteDrafts.removeValue(forKey: item.id)
                syncedNote = saved
                noteDraft = saved
            } else if noteDraft != saved {
                isRatingLocally = true
                do {
                    try store.setNote(noteDraft, for: item.id)
                    isRatingLocally = false
                    syncedNote = noteDraft
                    unsavedNoteDrafts.removeValue(forKey: item.id)
                } catch VocabError.cardNotFound {
                    isRatingLocally = false
                    unsavedNoteDrafts[item.id] = UnsavedNoteDraft(text: noteDraft, baseline: saved)
                    errorMessage = VocabError.cardNotFound.localizedDescription
                    advanceToNextValidCard(from: sessionIndex, deck: currentDeck, forceRemoveAtStart: true)
                    return false
                } catch {
                    isRatingLocally = false
                    unsavedNoteDrafts[item.id] = UnsavedNoteDraft(text: noteDraft, baseline: saved)
                    errorMessage = error.localizedDescription
                    return false
                }
            } else {
                syncedNote = saved
                unsavedNoteDrafts.removeValue(forKey: item.id)
            }
        }
        isRatingLocally = true
        defer { isRatingLocally = false }
        do {
            try store.rate(item.id, rating)
            advanceToNextValidCard(from: sessionIndex + 1, deck: currentDeck, shouldAutoPlay: true)
            return true
        } catch VocabError.logFailed {
            // progress 已成功寫入、僅 reviews.jsonl 失敗：視為已評分，換下一張並顯示錯誤，不可重複計分
            errorMessage = VocabError.logFailed.localizedDescription
            advanceToNextValidCard(from: sessionIndex + 1, deck: currentDeck, shouldAutoPlay: true)
            return true
        } catch VocabError.cardNotFound {
            errorMessage = VocabError.cardNotFound.localizedDescription
            advanceToNextValidCard(from: sessionIndex, deck: currentDeck, forceRemoveAtStart: true)
            return false
        } catch {
            errorMessage = error.localizedDescription
            if !cardExistsInStore(item.id) {
                advanceToNextValidCard(from: sessionIndex, deck: currentDeck, forceRemoveAtStart: true)
            }
            return false
        }
    }

    @discardableResult
    private func autoPlayCurrentWordIfNeeded() -> Bool {
        guard isAutoPlayWordEnabled else { return false }
        guard !isFlipped, currentItem != nil else { return false }
        guard canAutoPlay?() ?? true else { return false }
        return playWord(accent: selectedAccent)
    }

    @discardableResult
    func playWord(accent: VocabAccent) -> Bool {
        guard let item = currentItem else { return false }
        if selectedAccent != accent {
            selectedAccent = accent
        }
        let url: URL?
        switch accent {
        case .us:
            url = store.audioURL(for: item)
        case .uk:
            url = store.cacheURL(item.card.audio?.uk, source: item.id.source)
        }
        if let url {
            audio.playFile(url)
        } else {
            audio.speak(item.card.word, language: accent.speechLanguage)
        }
        return true
    }

    @discardableResult
    func replayAudio() -> Bool {
        playWord(accent: selectedAccent)
    }

    @discardableResult
    func playExampleEnglish(_ example: VocabExample) -> Bool {
        guard let item = currentItem else { return false }
        let relativePath = selectedAccent == .us ? example.audio?.us : example.audio?.uk
        if let url = store.cacheURL(relativePath, source: item.id.source) {
            audio.playFile(url)
        } else {
            audio.speak(example.en, language: selectedAccent.speechLanguage)
        }
        return true
    }

    @discardableResult
    func playExampleChinese(_ example: VocabExample) -> Bool {
        guard let zh = example.zh, !zh.isEmpty else { return false }
        audio.speak(zh, language: "zh-TW")
        return true
    }

    static func formatAskAIPrompt(for card: VocabCard) -> String {
        var header = card.word
        if let phonetic = card.phonetic, !phonetic.isEmpty { header += " \(phonetic)" }
        if let pos = card.partOfSpeech, !pos.isEmpty { header += " (\(pos))" }
        var lines: [String] = [
            L("請幫我解釋這個英文單字，補充常見搭配、容易混淆的字與額外例句："),
            "",
            "\(L("單字"))：\(header)",
            "\(L("解釋"))：\(card.meaning)"
        ]
        if let senses = card.senses, !senses.isEmpty {
            let formatted = senses.compactMap { sense -> String? in
                guard !sense.meanings.isEmpty else { return nil }
                let joined = sense.meanings.joined(separator: "；")
                if let pos = sense.pos, !pos.isEmpty {
                    return "(\(pos)) \(joined)"
                }
                return joined
            }
            if !formatted.isEmpty {
                let extra = formatted.joined(separator: " / ")
                if extra != card.meaning {
                    lines.append("  \(extra)")
                }
            }
        }
        if !card.examples.isEmpty {
            lines.append("\(L("例句"))：")
            for ex in card.examples {
                if let zh = ex.zh, !zh.isEmpty {
                    lines.append("- \(ex.en)（\(zh)）")
                } else {
                    lines.append("- \(ex.en)")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    @discardableResult
    func askAI() -> Bool {
        guard let item = currentItem else { return false }
        errorMessage = nil
        let prompt = Self.formatAskAIPrompt(for: item.card)
        let ok = onAskAI?(prompt) ?? false
        statusMessage = ok ? L("已將單字送進左邊聊天室") : L("旁邊沒有可送出的聊天室")
        return ok
    }

    @discardableResult
    func saveNote() -> Bool {
        guard let item = currentItem else { return true }
        guard noteDraft != syncedNote || unsavedNoteDrafts[item.id] != nil else { return true }
        let saved = store.progress[item.id]?.note ?? ""
        if let pending = unsavedNoteDrafts[item.id],
           noteDraft == pending.text,
           saved != pending.baseline {
            unsavedNoteDrafts.removeValue(forKey: item.id)
            syncedNote = saved
            noteDraft = saved
            errorMessage = nil
            return true
        }
        guard noteDraft != saved else {
            syncedNote = saved
            unsavedNoteDrafts.removeValue(forKey: item.id)
            return true
        }
        do {
            try store.setNote(noteDraft, for: item.id)
            syncedNote = noteDraft
            unsavedNoteDrafts.removeValue(forKey: item.id)
            errorMessage = nil
            return true
        } catch {
            unsavedNoteDrafts[item.id] = UnsavedNoteDraft(text: noteDraft, baseline: saved)
            errorMessage = error.localizedDescription
            return false
        }
    }

    func restartProgress() {
        do {
            try store.restartProgress()
            unsavedNoteDrafts.removeAll()
            errorMessage = nil
            statusMessage = L("已重新建立學習進度")
            if let deckKey = activeDeckKey,
               let deck = store.visibleDecks.first(where: { $0.key == deckKey }) {
                _ = enterDeck(deck)
            } else {
                refreshWall()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 處理卡片區快捷鍵：只在卡片區是焦點、無修飾鍵且目前有學習中的卡片時生效。
    /// Enter／Space：翻面（背面再按不動作）；未翻面時 ←／↓／→ 不評分；
    /// ← 我會了（good）、↓ 不太熟（hard）、→ 不記得（again）；
    /// 1 美式、2 英式、R 重播上次口音、E 問 AI。
    @discardableResult
    func handleKey(
        _ key: String,
        modifiers: NSEvent.ModifierFlags = [],
        cardFocused: Bool? = nil
    ) -> Bool {
        let focused = cardFocused ?? isCardFocused
        guard focused else { return false }
        guard modifiers.intersection([.command, .control, .option]).isEmpty else { return false }
        guard currentItem != nil else { return false }
        switch key {
        case " ", "\r", "\n":
            guard !isFlipped else { return false }
            flipToBack()
            return true
        case "←", String(UnicodeScalar(NSLeftArrowFunctionKey)!):
            guard isFlipped else { return false }
            return rate(.good)
        case "↓", String(UnicodeScalar(NSDownArrowFunctionKey)!):
            guard isFlipped else { return false }
            return rate(.hard)
        case "→", String(UnicodeScalar(NSRightArrowFunctionKey)!):
            guard isFlipped else { return false }
            return rate(.again)
        case "1":
            return playWord(accent: .us)
        case "2":
            return playWord(accent: .uk)
        case "r", "R":
            return replayAudio()
        case "e", "E":
            return askAI()
        default:
            return false
        }
    }

    /// 將 NSEvent 正規化為卡片快捷鍵字元（含實體鍵碼對照，輸入法開啟時也能按 Enter／Space／方向鍵／1／2／R／E）。
    static func keyString(for event: NSEvent) -> String? {
        switch event.keyCode {
        case 36, 76: return "\r"
        case 49: return " "
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 18, 83: return "1"
        case 19, 84: return "2"
        case 15: return "r"
        case 14: return "e"
        default:
            guard let chars = event.charactersIgnoringModifiers, chars.count == 1 else { return nil }
            return chars
        }
    }
}

struct VocabView: View {
    @Environment(\.uiScale) private var s
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: VocabViewModel
    @ObservedObject var store: VocabStore
    var onRequestCardFocus: () -> Void = {}

    private var canvasBackground: Color {
        colorScheme == .dark ? Color(red: 0.11, green: 0.11, blue: 0.12) : Color(nsColor: .windowBackgroundColor)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let reason = model.writeProtectionReason {
                writeProtectionBanner(reason)
            }
            if !store.loadErrors.isEmpty || model.syncErrorMessage != nil || model.errorMessage != nil {
                errorBanner
            }
            if !model.isStudying, (model.syncProgressText != nil || model.syncStatusText != nil) {
                syncBanner
            }
            if model.isStudying, let item = model.currentItem {
                VocabStudyView(
                    model: model,
                    store: store,
                    item: item,
                    onRequestCardFocus: onRequestCardFocus
                )
            } else {
                VocabWallView(
                    model: model,
                    store: store,
                    onRequestCardFocus: onRequestCardFocus
                )
            }
        }
        .background(canvasBackground)
        .contentShape(Rectangle())
        .onAppear {
            model.refreshAdapters()
        }
        .onTapGesture {
            onRequestCardFocus()
        }
    }

    private func writeProtectionBanner(_ reason: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12 * s))
                .foregroundStyle(Color.orange)
                .padding(.top, 1)
            Text(reason)
                .font(InterfaceFont.swiftUIFont(size: 12 * s))
                .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.1))
    }

    private var syncBanner: some View {
        HStack(spacing: 8) {
            if let progressText = model.syncProgressText {
                ProgressView()
                    .controlSize(.small)
                Text(progressText)
                    .font(InterfaceFont.swiftUIFont(size: 12 * s))
                    .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
            } else if let statusText = model.syncStatusText {
                Image(systemName: model.isSyncLockedNotice ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 12 * s))
                    .foregroundStyle(model.isSyncLockedNotice ? Color.orange : Color.green)
                Text(statusText)
                    .font(InterfaceFont.swiftUIFont(size: 12 * s))
                    .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.04))
    }

    private var errorBanner: some View {
        let loadMessages = store.loadErrors.map(\.localizedDescription)
        let extraSyncMessage: String? = {
            guard let msg = model.syncErrorMessage, !loadMessages.contains(msg) else { return nil }
            return msg
        }()
        let extraCardMessage: String? = {
            guard let msg = model.errorMessage, !loadMessages.contains(msg), msg != extraSyncMessage else { return nil }
            return msg
        }()
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(loadMessages.enumerated()), id: \.offset) { _, message in
                Text(message)
                    .font(InterfaceFont.swiftUIFont(size: 12 * s))
                    .foregroundStyle(Color.red)
            }
            if let message = extraSyncMessage {
                Text(message)
                    .font(InterfaceFont.swiftUIFont(size: 12 * s))
                    .foregroundStyle(Color.red)
            }
            if let message = extraCardMessage {
                Text(message)
                    .font(InterfaceFont.swiftUIFont(size: 12 * s))
                    .foregroundStyle(Color.red)
            }
            if store.progressLocked {
                Button(L("重新開始")) {
                    model.restartProgress()
                    onRequestCardFocus()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.red.opacity(0.08))
    }
}

/// AppKit 容器：掛在 ChatPane 右半邊，負責視窗焦點追蹤與只在卡片區有焦點時接收鍵盤快捷鍵。
@MainActor
final class VocabHostView: NSView {
    let model: VocabViewModel
    private let hosting: NSHostingView<AnyView>
    private var responderObservation: NSKeyValueObservation?

    var onAskAI: ((String) -> Bool)? {
        get { model.onAskAI }
        set { model.onAskAI = newValue }
    }

    init(
        store: VocabStore,
        audio: VocabAudioPlaying? = nil,
        writeProtectionReason: (() -> String?)? = nil
    ) {
        let vm = VocabViewModel(
            store: store,
            audio: audio ?? SystemVocabAudioPlayer(),
            writeProtectionReason: writeProtectionReason
        )
        self.model = vm
        self.hosting = NSHostingView(rootView: AnyView(EmptyView()))
        super.init(frame: .zero)
        vm.canAutoPlay = { [weak self] in
            self?.isVisibleInForegroundWindow ?? false
        }
        let root = Scaled { [weak self] in
            VocabView(model: vm, store: store) {
                self?.focusCard()
            }
        }
        hosting.rootView = AnyView(root)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: trailingAnchor),
            hosting.topAnchor.constraint(equalTo: topAnchor),
            hosting.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        model.isCardFocused = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        syncFocusState()
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        responderObservation?.invalidate()
        responderObservation = window?.observe(\.firstResponder, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.syncFocusState()
            }
        }
        syncFocusState()
    }

    /// 只有 firstResponder 在卡片容器內、且不是可編輯的文字輸入框（如筆記欄或聊天輸入框）時，才算卡片區有焦點。
    static func isCardAreaResponder(_ responder: NSResponder?, host: NSView) -> Bool {
        guard let responder else { return false }
        if responder === host { return true }
        if let textView = responder as? NSTextView, textView.isEditable { return false }
        if let view = responder as? NSView { return view.isDescendant(of: host) }
        return false
    }

    /// 視窗在前景且單字面板本身掛載於視窗階層中且未被隱藏，才允許新卡片自動發音（不要求卡片區取得焦點，亦不改焦點）。
    static func isAutoPlayAllowed(
        appActive: Bool,
        windowVisible: Bool,
        windowKey: Bool,
        windowMiniaturized: Bool,
        hasWindow: Bool,
        hiddenOrAncestorHidden: Bool
    ) -> Bool {
        appActive && hasWindow && windowVisible && windowKey && !windowMiniaturized && !hiddenOrAncestorHidden
    }

    var isVisibleInForegroundWindow: Bool {
        guard let window else { return false }
        return Self.isAutoPlayAllowed(
            appActive: NSApp?.isActive == true,
            windowVisible: window.isVisible,
            windowKey: window.isKeyWindow,
            windowMiniaturized: window.isMiniaturized,
            hasWindow: true,
            hiddenOrAncestorHidden: isHiddenOrHasHiddenAncestor
        )
    }

    var isCardAreaFocused: Bool {
        Self.isCardAreaResponder(window?.firstResponder, host: self)
    }

    func syncFocusState() {
        let focused = isCardAreaFocused
        if model.isCardFocused != focused {
            model.isCardFocused = focused
        }
    }

    func focusCard() {
        guard let w = window else {
            model.isCardFocused = true
            return
        }
        if w.firstResponder !== self {
            w.makeFirstResponder(self)
        }
        syncFocusState()
    }

    override func mouseDown(with event: NSEvent) {
        focusCard()
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let focused = isCardAreaFocused
        guard focused, let key = VocabViewModel.keyString(for: event) else {
            super.keyDown(with: event)
            return
        }
        if model.handleKey(key, modifiers: event.modifierFlags, cardFocused: focused) {
            return
        }
        // 學習中按下卡片專用鍵但目前狀態不動作（例如背面按 Enter／空白、正面按方向鍵），避免觸發系統嗶聲
        if model.isStudying,
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           [" ", "\r", "\n", "←", "↓", "→"].contains(key) {
            return
        }
        super.keyDown(with: event)
    }
}
