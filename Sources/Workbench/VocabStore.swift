import Combine
import CryptoKit
import Foundation

struct VocabSyncResult: Equatable {
    let source: String
    let cardCount: Int
    let deckCount: Int
    let completedAt: Date
}

enum VocabSyncState: Equatable {
    case idle
    case syncing(String)
    case succeeded(VocabSyncResult)
    case failed(String, VocabError)
}

@MainActor
final class VocabStore: ObservableObject {
    @Published private(set) var decks: [VocabDeck] = [] { didSet { stateDidChange.send() } }
    @Published private(set) var progress: [VocabKey: VocabProgress] = [:] { didSet { stateDidChange.send() } }
    @Published private(set) var loadErrors: [VocabError] = [] { didSet { stateDidChange.send() } }
    @Published private(set) var syncState: VocabSyncState = .idle
    @Published private(set) var settings = VocabSettings() { didSet { stateDidChange.send() } }
    private let settingsFile = "vocab-settings.json"
    var dailyLimit: Int {
        get { settings.dailyLimit }
        set {
            var next = settings
            next.dailyLimit = newValue
            do { try saveSettings(next) }
            catch {
                let failure = error as? VocabError ?? .writeFailed(settingsFile)
                if !loadErrors.contains(failure) { loadErrors.append(failure) }
            }
        }
    }
    /// 在 decks／progress／dailyLimit／loadErrors 實際寫入完成後（didSet）同步發送，供多個單字面板即時同步。
    let stateDidChange = PassthroughSubject<Void, Never>()
    private(set) var progressLocked = false
    let root: URL
    var adaptersDirectory: URL { root.appendingPathComponent("adapters", isDirectory: true) }
    var isSyncing: Bool {
        if case .syncing = syncState { return true }
        return false
    }
    var hasRealDecks: Bool {
        decks.contains { $0.source != "mock" && !$0.cards.isEmpty }
    }
    private let now: () -> Date
    private let calendar: Calendar
    private let timeout: TimeInterval
    private var log: URL { root.appendingPathComponent("reviews.jsonl") }
    private nonisolated(unsafe) var syncTask: Task<Void, Never>?

    deinit {
        syncTask?.cancel()
    }

    init(root: URL = Edition.support("vocab"), now: @escaping () -> Date = Date.init,
         timeZone: TimeZone = .autoupdatingCurrent, dailyLimit: Int? = nil,
         adapterTimeout: TimeInterval = 600) throws {
        self.root = root
        self.now = now
        self.timeout = adapterTimeout
        var local = Calendar(identifier: .gregorian)
        local.timeZone = timeZone
        calendar = local
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let names = try fm.contentsOfDirectory(atPath: root.path)
        if let saved: [VocabDeck] = try read("decks.json") {
            decks = saved
        } else if names.contains(where: { $0.hasPrefix("decks.json.corrupt-") }) && loadErrors.isEmpty {
            loadErrors.append(.corrupt("decks.json"))
        } else if loadErrors.isEmpty {
            decks = [VocabMock.deck]
            try save(decks, "decks.json")
        }
        if let saved: [VocabKey: VocabProgress] = try read("progress.json") {
            progress = saved
        } else if loadErrors.contains(.corrupt("progress.json")) ||
                    names.contains(where: { $0.hasPrefix("progress.json.corrupt-") }) {
            progressLocked = true
            loadErrors.append(.locked)
        }
        do {
            if let saved: VocabSettings = try read(settingsFile) { settings = saved }
        } catch {
            loadErrors.append(.corrupt(settingsFile))
        }
        if let dailyLimit { settings.dailyLimit = max(0, dailyLimit) }
    }

    func saveSettings(_ next: VocabSettings) throws {
        guard next.isValid else { throw VocabError.invalid }
        do { try save(next, settingsFile) }
        catch { throw VocabError.writeFailed(settingsFile) }
        loadErrors.removeAll { $0 == .invalid || $0 == .corrupt(settingsFile) || $0 == .writeFailed(settingsFile) }
        settings = next
    }

    private func read<T: Decodable>(_ file: String) throws -> T? {
        let url = root.appendingPathComponent(file)
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch {
            let prefix = file + ".corrupt-"
            if file == settingsFile {
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                let destination = root.appendingPathComponent(prefix + digest)
                if !FileManager.default.fileExists(atPath: destination.path) {
                    try data.write(to: destination, options: .withoutOverwriting)
                }
            } else {
                let backup = prefix + String(now().timeIntervalSince1970) + "-" + UUID().uuidString
                try FileManager.default.moveItem(at: url, to: root.appendingPathComponent(backup))
            }
            loadErrors.append(.corrupt(file))
            return nil
        }
    }

    private nonisolated static func writeAtomicJSON<T: Encodable>(_ value: T, to url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    private func save<T: Encodable>(_ value: T, _ file: String) throws {
        try Self.writeAtomicJSON(value, to: root.appendingPathComponent(file))
    }

    /// 列出 <vocab>/adapters/*/ 底下符合名稱規則且具可執行 run 檔的外部來源名稱（依字母排序）。
    func availableAdapters() -> [String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: adaptersDirectory.path) else { return [] }
        return entries.sorted().filter { name in
            guard ExternalVocabAdapter.isValidName(name) else { return false }
            let dirURL = adaptersDirectory.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dirURL.path, isDirectory: &isDir), isDir.boolValue else { return false }
            let runURL = dirURL.appendingPathComponent("run")
            var runIsDir: ObjCBool = false
            guard fm.fileExists(atPath: runURL.path, isDirectory: &runIsDir), !runIsDir.boolValue else { return false }
            return fm.isExecutableFile(atPath: runURL.path)
        }
    }

    func formattedSyncTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    func restartProgress() throws {
        guard progressLocked else { return }
        try save([VocabKey: VocabProgress](), "progress.json")
        progressLocked = false
        progress = [:]
        loadErrors.removeAll { $0 == .locked || $0 == .corrupt("progress.json") }
        if case .failed(_, .locked) = syncState {
            syncState = .idle
        }
    }

    private func performSync(name: String) async throws -> VocabSyncResult {
        if loadErrors.contains(.corrupt("decks.json")) { throw VocabError.corrupt("decks.json") }
        let adapter = ExternalVocabAdapter(name: name, root: root, timeout: timeout)
        let incoming = try await adapter.sync()
        try Task.checkCancellation()
        if loadErrors.contains(.corrupt("decks.json")) { throw VocabError.corrupt("decks.json") }
        let merged = decks.filter { $0.source != name } + incoming
        let decksURL = root.appendingPathComponent("decks.json")
        do {
            try await Task.detached(priority: .userInitiated) {
                try Self.writeAtomicJSON(merged, to: decksURL)
            }.value
        } catch { throw VocabError.writeFailed("decks.json") }
        decks = merged
        try seed(incoming)
        let cardCount = incoming.reduce(0) { $0 + $1.cards.count }
        return VocabSyncResult(source: name, cardCount: cardCount, deckCount: incoming.count, completedAt: now())
    }

    @discardableResult
    func sync(name: String) async throws -> VocabSyncResult {
        if loadErrors.contains(.corrupt("decks.json")) {
            syncState = .failed(name, .corrupt("decks.json"))
            throw VocabError.corrupt("decks.json")
        }
        guard !isSyncing else { throw VocabError.failed }
        syncState = .syncing(name)
        do {
            let result = try await performSync(name: name)
            syncState = .succeeded(result)
            return result
        } catch is CancellationError {
            if case .syncing(name) = syncState { syncState = .idle }
            throw CancellationError()
        } catch let error as VocabError {
            syncState = .failed(name, error)
            throw error
        } catch {
            syncState = .failed(name, .failed)
            throw error
        }
    }

    /// 由介面觸發的背景同步：掛在共用 VocabStore 上，面板關閉或切換分區時不當機、也不會重複啟動。
    @discardableResult
    func startSync(name: String) -> Task<Void, Never>? {
        guard !isSyncing else { return nil }
        if loadErrors.contains(.corrupt("decks.json")) {
            syncState = .failed(name, .corrupt("decks.json"))
            return nil
        }
        syncState = .syncing(name)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.syncTask = nil }
            do {
                let result = try await self.performSync(name: name)
                self.syncState = .succeeded(result)
            } catch is CancellationError {
                if case .syncing(name) = self.syncState {
                    self.syncState = .idle
                }
            } catch let error as VocabError {
                self.syncState = .failed(name, error)
            } catch {
                self.syncState = .failed(name, .failed)
            }
        }
        syncTask = task
        return task
    }

    private func seed(_ incoming: [VocabDeck]) throws {
        let date = now()
        var next = progress
        var changed = false
        for deck in incoming {
            for card in deck.cards {
                guard let score = card.seedScore else { continue }
                let key = VocabKey(source: deck.source, deckID: deck.id, cardID: card.id)
                var value = next[key] ?? VocabProgress()
                guard value.seeded != true else { continue }
                if value.state == nil, score >= 80 {
                    // FNV-1a 在不同程序間固定，Swift 的 hashValue 則會變動。
                    let bytes = [key.source, key.deckID, key.cardID].joined(separator: "\0").utf8
                    let hash = bytes.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
                    let due = calendar.date(byAdding: .day, value: 1 + Int(hash % 30), to: date) ?? .distantFuture
                    value.state = VocabSRS(intervalDays: 30, due: due, reps: 3)
                }
                value.seeded = true
                next[key] = value
                changed = true
            }
        }
        guard changed else { return }
        guard !progressLocked else { throw VocabError.locked }
        do { try save(next, "progress.json") }
        catch { throw VocabError.writeFailed("progress.json") }
        progress = next
    }

    func audioURL(for item: VocabItem) -> URL? {
        cacheURL(item.card.audio?.us, source: item.id.source)
    }

    func cacheURL(_ path: String?, source: String) -> URL? {
        guard let path, let url = try? ExternalVocabAdapter(name: source, root: root).audioURL(path),
              FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        return url
    }

    var visibleDecks: [VocabDeck] {
        let hideMock = hasRealDecks
        if !hideMock && !decks.contains(where: { !$0.cards.isEmpty }) &&
            !loadErrors.contains(.corrupt("decks.json")) {
            return [VocabMock.deck]
        }
        let order = Dictionary(uniqueKeysWithValues: settings.deckOrder.enumerated().map { ($1, $0) })
        return decks.filter { !$0.cards.isEmpty && (!hideMock || $0.source != "mock") }
            .sorted { order[$0.key, default: Int.max] < order[$1.key, default: Int.max] }
    }

    func progressPercent(for deck: VocabDeck) -> Double {
        guard !deck.cards.isEmpty else { return 0 }
        let mastered = deck.cards.reduce(0) { count, card in
            let key = VocabKey(source: deck.source, deckID: deck.id, cardID: card.id)
            return count + ((progress[key]?.state?.intervalDays ?? 0) >= 21 ? 1 : 0)
        }
        return 100 * Double(mastered) / Double(deck.cards.count)
    }

    /// 每次進入時呼叫一次，這輪的分母為 items.count。
    func session(for deck: VocabDeck) -> VocabSession {
        makeSession(visibleDecks.filter { $0.key == deck.key }, limit: settings.sessionSize)
    }

    /// 舊版跨字庫佇列，不套用單本的張數限制。
    func queue() -> [VocabItem] {
        makeSession(visibleDecks, limit: .max).items
    }

    private func remainingNewCards(at date: Date) -> Int {
        let dayInterval = calendar.dateInterval(of: .day, for: date)
        let dayStart = dayInterval?.start ?? calendar.startOfDay(for: date)
        let dayEnd = dayInterval?.end ?? (calendar.date(byAdding: .day, value: 1, to: dayStart) ?? .distantFuture)
        let hideMock = hasRealDecks
        var used = 0
        for (key, value) in progress {
            if hideMock && key.source == "mock" { continue }
            if let first = value.firstReviewed, first >= dayStart && first < dayEnd {
                used += 1
            }
        }
        return max(0, dailyLimit - used)
    }

    private func makeSession(_ activeDecks: [VocabDeck], limit: Int) -> VocabSession {
        let date = now()
        let remainingFresh = remainingNewCards(at: date)
        var due: [(VocabItem, Date)] = []
        var fresh: [VocabItem] = []
        if remainingFresh > 0 {
            fresh.reserveCapacity(min(remainingFresh, 64))
        }
        var hasFresh = false
        for deck in activeDecks {
            for card in deck.cards {
                let key = VocabKey(source: deck.source, deckID: deck.id, cardID: card.id)
                if let state = progress[key]?.state {
                    if state.due <= date {
                        due.append((VocabItem(id: key, card: card), state.due))
                    }
                } else {
                    hasFresh = true
                    if fresh.count < min(limit, remainingFresh) {
                        fresh.append(VocabItem(id: key, card: card))
                    }
                }
            }
        }
        if due.count > 1 {
            due.sort { $0.1 < $1.1 }
        }
        var items = due.prefix(limit).map { $0.0 }
        items.append(contentsOf: fresh.prefix(limit - items.count))
        return VocabSession(items: items, dailyLimitReached: items.isEmpty && hasFresh && remainingFresh == 0)
    }

    private func validateWrite(_ key: VocabKey) throws {
        guard !progressLocked else { throw VocabError.locked }
        func containsCard(_ deck: VocabDeck) -> Bool {
            deck.source == key.source && deck.id == key.deckID && deck.cards.contains { $0.id == key.cardID }
        }
        // 空字庫時，介面可能使用未寫入 decks.json 的範例字庫。
        guard decks.contains(where: containsCard) ||
                (key.source == "mock" && visibleDecks.contains(where: containsCard)) else {
            throw VocabError.cardNotFound
        }
    }

    private func update(_ key: VocabKey, _ value: VocabProgress) throws {
        var copy = progress
        copy[key] = value
        try save(copy, "progress.json")
        progress = copy
    }

    func setNote(_ note: String, for key: VocabKey) throws {
        try validateWrite(key)
        var value = progress[key] ?? VocabProgress()
        value.note = note
        try update(key, value)
    }

    func rate(_ key: VocabKey, _ rating: VocabRating) throws {
        let date = now()
        var value = progress[key] ?? VocabProgress()
        try validateWrite(key)
        if value.state == nil && remainingNewCards(at: date) == 0 {
            throw VocabError.dailyLimitReached
        }
        let state = (value.state ?? VocabSRS(due: date)).rated(rating, at: date, calendar: calendar)
        value.state = state
        // seeded 只表示已檢查。真正種入的卡已有狀態，且不會有首次學習日期。
        if progress[key]?.state == nil { value.firstReviewed = value.firstReviewed ?? date }
        let review = VocabReview(key: key, date: date, rating: rating, state: state)
        var line = try JSONEncoder().encode(review)
        line.append(10)
        try update(key, value)
        do {
            if !FileManager.default.fileExists(atPath: log.path) {
                try line.write(to: log, options: .atomic)
                return
            }
            let handle = try FileHandle(forUpdating: log)
            defer { try? handle.close() }
            let end = try handle.seekToEnd()
            if end > 0 {
                try handle.seek(toOffset: end - 1)
                if try handle.read(upToCount: 1)?.first != 10 { line.insert(10, at: 0) }
                try handle.seekToEnd()
            }
            try handle.write(contentsOf: line)
        } catch { throw VocabError.logFailed }
    }

    func reviews() throws -> [VocabReview] {
        guard FileManager.default.fileExists(atPath: log.path) else { return [] }
        let decoder = JSONDecoder()
        return try Data(contentsOf: log).split(separator: 10).compactMap {
            try? decoder.decode(VocabReview.self, from: $0)
        }
    }
}
