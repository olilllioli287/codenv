import Foundation
import Darwin

/// 模型清單中的單一模型項目（Codex／agy 共用）。
struct CatalogModel: Codable, Equatable {
    let id: String
    let name: String
    /// 該模型支援的思考強度（空陣列代表固定型、不提供強度拉桿）。
    let levels: [String]
    /// 預設強度（Codex 來自 default_reasoning_level；agy 為代表 id 的尾碼，固定型為 nil）。
    let defaultLevel: String?
    /// Codex 的 visibility 欄位（如 "list"／"hide"）；agy 為 nil。
    let visibility: String?
    /// Codex 的 priority 欄位（小者優先）；agy 為 nil。
    let priority: Int?
    /// agy 同基底合併前的所有完整 id（供 CommanderEngine allowed 檢查）；Codex 為 nil（等同 [id]）。
    let allIDs: [String]?

    init(
        id: String,
        name: String,
        levels: [String],
        defaultLevel: String? = nil,
        visibility: String? = nil,
        priority: Int? = nil,
        allIDs: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.levels = levels
        self.defaultLevel = defaultLevel
        self.visibility = visibility
        self.priority = priority
        self.allIDs = allIDs
    }
}

/// 單一引擎的快取快照（每引擎一份存進 appDefaults，含取得時間與每模型歷史強度表）。
struct ModelCatalogSnapshot: Codable, Equatable {
    let fetchedAt: Date
    let models: [CatalogModel]
    let hiddenModels: [CatalogModel]
    /// 歷史成功清單見過的強度表（Codex key＝model id；agy key＝base id），供已下架模型保留最後一次強度選項。
    let knownLevels: [String: [String]]
    let knownDefaultLevels: [String: String]
    let knownNames: [String: String]
}

enum ModelCatalogSource: String, Equatable {
    case cli
    case cache
    case builtin
}

enum ModelCatalogCLIResult: Equatable {
    case success(String)
    case failed(exitCode: Int32, detail: String)
    case timedOut
    case notInstalled
}

/// Codex／agy 模型選單自動偵測與快取管理：
/// 啟動時與之後每 24 小時於背景呼叫本機 CLI（`codex debug models`、`agy models`），
/// 失敗／逾時／空清單時依序回退「上次成功快取 → 內建清單」，並寫一行 EventLog。
final class ModelCatalog {
    enum Engine: String, CaseIterable {
        case codex
        case agy

        var defaultsKey: String { "modelCatalog.\(rawValue).v1" }
    }

    typealias CLIRunner = (_ executable: String, _ arguments: [String], _ timeout: TimeInterval) -> ModelCatalogCLIResult

    static var shared = ModelCatalog()
    static let didUpdate = Notification.Name("codenv.modelCatalogDidUpdate")
    static let refreshInterval: TimeInterval = 24 * 3600
    static let cliTimeout: TimeInterval = 15
    static let agyLevelOrder = ["low", "medium", "high", "xhigh"]

    private let defaults: UserDefaults
    private let runner: CLIRunner
    private let codexExecutableProvider: () -> String?
    private let agyExecutableProvider: () -> String?
    private let logHandler: (String, String) -> Void
    private let notifyHandler: () -> Void

    private let lock = NSLock()
    private var snapshots: [Engine: ModelCatalogSnapshot] = [:]
    private var sources: [Engine: ModelCatalogSource] = [:]
    private var loadedFromDefaults: Set<Engine> = []
    private let workQueue = DispatchQueue(label: "codenv.modelCatalog", qos: .utility)
    private var periodicTimer: DispatchSourceTimer?

    init(
        defaults: UserDefaults = appDefaults,
        runner: @escaping CLIRunner = ModelCatalog.defaultCLIRunner,
        codexExecutable: @escaping () -> String? = { CodexBridge.installed ? CodexBridge.executable : nil },
        agyExecutable: @escaping () -> String? = { (AgyBridge.enabled && AgyBridge.installed) ? AgyBridge.executable : nil },
        log: @escaping (String, String) -> Void = { EventLog.log($0, $1) },
        notify: @escaping () -> Void = {
            if Thread.isMainThread {
                NotificationCenter.default.post(name: ModelCatalog.didUpdate, object: nil)
            } else {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: ModelCatalog.didUpdate, object: nil)
                }
            }
        }
    ) {
        self.defaults = defaults
        self.runner = runner
        self.codexExecutableProvider = codexExecutable
        self.agyExecutableProvider = agyExecutable
        self.logHandler = log
        self.notifyHandler = notify
    }

    deinit {
        periodicTimer?.cancel()
    }

    // MARK: - 啟動與排程

    /// App 啟動時呼叫：立刻於背景偵測一次（啟動必跑），之後每 24 小時偵測一次，不擋 UI。
    func start() {
        lock.lock()
        let alreadyStarted = periodicTimer != nil
        if !alreadyStarted {
            let timer = DispatchSource.makeTimerSource(queue: workQueue)
            timer.schedule(deadline: .now() + Self.refreshInterval, repeating: Self.refreshInterval)
            timer.setEventHandler { [weak self] in
                self?.refreshSync(isLaunch: false, force: false, now: Date())
            }
            timer.resume()
            periodicTimer = timer
        }
        lock.unlock()
        refreshIfNeeded(isLaunch: true, force: false)
        if self === ModelCatalog.shared {
            ExternalModelServer.shared.start()
        }
    }

    /// 供設定頁「重新偵測」按鈕或測試立即於背景重測一次。
    func refreshNow(now: Date = Date(), completion: (() -> Void)? = nil) {
        refreshIfNeeded(isLaunch: false, force: true, now: now, completion: completion)
        if self === ModelCatalog.shared {
            ExternalModelServer.shared.refreshNow(now: now)
        }
    }

    /// 背景執行緒檢查並更新清單；未滿 24 小時不重跑（除非 `isLaunch` 或 `force` 為 true）。
    func refreshIfNeeded(isLaunch: Bool = false, force: Bool = false, now: Date = Date(), completion: (() -> Void)? = nil) {
        workQueue.async { [weak self] in
            self?.refreshSync(isLaunch: isLaunch, force: force, now: now)
            if let completion {
                DispatchQueue.main.async { completion() }
            }
        }
    }

    /// 同步執行偵測（供背景佇列、單元測試與隔離探針使用）。
    func refreshSync(isLaunch: Bool = false, force: Bool = false, now: Date = Date()) {
        let resolveExecutables: () -> [Engine: String?] = { [self] in
            [
                .codex: codexExecutableProvider(),
                .agy: agyExecutableProvider(),
            ]
        }
        let executables: [Engine: String?]
        if Thread.isMainThread {
            executables = resolveExecutables()
        } else {
            executables = DispatchQueue.main.sync(execute: resolveExecutables)
        }

        var updatedAny = false
        for engine in Engine.allCases {
            if refreshEngineSync(engine, executable: executables[engine] ?? nil, isLaunch: isLaunch, force: force, now: now) {
                updatedAny = true
            }
        }
        if updatedAny {
            notifyHandler()
        }
    }

    @discardableResult
    private func refreshEngineSync(_ engine: Engine, executable: String?, isLaunch: Bool, force: Bool, now: Date) -> Bool {
        lock.lock()
        ensureLoadedLocked(engine)
        let existingSnapshot = snapshots[engine]
        let needsRefresh: Bool
        if force || isLaunch {
            needsRefresh = true
        } else if let existingSnapshot {
            needsRefresh = now.timeIntervalSince(existingSnapshot.fetchedAt) >= Self.refreshInterval
        } else {
            needsRefresh = true
        }
        lock.unlock()

        guard needsRefresh else { return false }

        let arguments: [String]
        switch engine {
        case .codex:
            arguments = ["debug", "models"]
        case .agy:
            arguments = ["models"]
        }

        guard let exe = executable, !exe.isEmpty else {
            recordFallback(engine: engine, reason: "未安裝或未啟用")
            return false
        }

        let result = runner(exe, arguments, Self.cliTimeout)
        switch result {
        case .notInstalled:
            recordFallback(engine: engine, reason: "找不到可執行檔")
            return false
        case .timedOut:
            recordFallback(engine: engine, reason: "逾時 \(Int(Self.cliTimeout)) 秒")
            return false
        case .failed(let code, let detail):
            let extra = detail.isEmpty ? "" : "（\(detail)）"
            recordFallback(engine: engine, reason: "指令失敗（結束碼 \(code)）\(extra)")
            return false
        case .success(let output):
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                recordFallback(engine: engine, reason: "輸出為空")
                return false
            }
            switch engine {
            case .codex:
                guard let parsed = Self.parseCodexModels(output), !parsed.listed.isEmpty else {
                    recordFallback(engine: engine, reason: "解析不出可用模型（或清單為空）")
                    return false
                }
                let merged = buildSnapshot(
                    engine: .codex,
                    fetchedAt: now,
                    models: parsed.listed,
                    hiddenModels: parsed.hidden,
                    previous: existingSnapshot
                )
                saveSnapshot(merged, for: .codex)
                logHandler("模型清單", "codex 偵測完成（\(parsed.listed.count) 筆，未列出 \(parsed.hidden.count) 筆）")
                return true
            case .agy:
                guard let parsed = Self.parseAgyModels(output), !parsed.isEmpty else {
                    recordFallback(engine: engine, reason: "解析不出可用模型（或清單為空）")
                    return false
                }
                let merged = buildSnapshot(
                    engine: .agy,
                    fetchedAt: now,
                    models: parsed,
                    hiddenModels: [],
                    previous: existingSnapshot
                )
                saveSnapshot(merged, for: .agy)
                logHandler("模型清單", "agy 偵測完成（\(parsed.count) 個基底模型）")
                return true
            }
        }
    }

    private func recordFallback(engine: Engine, reason: String) {
        lock.lock()
        ensureLoadedLocked(engine)
        let hasCache = snapshots[engine] != nil
        let target: ModelCatalogSource = hasCache ? .cache : .builtin
        sources[engine] = target
        let count: Int
        if let snap = snapshots[engine] {
            count = snap.models.count
        } else {
            count = engine == .codex ? Self.builtinCodexModels.count : Self.builtinAgyModels.count
        }
        lock.unlock()
        let targetName = hasCache ? "快取" : "內建"
        logHandler("模型清單", "\(engine.rawValue) 偵測失敗（\(reason)），回退至\(targetName)（\(count) 筆）")
    }

    private func buildSnapshot(
        engine: Engine,
        fetchedAt: Date,
        models: [CatalogModel],
        hiddenModels: [CatalogModel],
        previous: ModelCatalogSnapshot?
    ) -> ModelCatalogSnapshot {
        var knownLevels = previous?.knownLevels ?? [:]
        var knownDefaultLevels = previous?.knownDefaultLevels ?? [:]
        var knownNames = previous?.knownNames ?? [:]

        for item in models + hiddenModels {
            let key = engine == .agy ? AgyBridge.base(item.id) : item.id
            knownLevels[key] = item.levels
            if let def = item.defaultLevel {
                knownDefaultLevels[key] = def
            } else if item.levels.isEmpty {
                knownDefaultLevels.removeValue(forKey: key)
            }
            knownNames[key] = item.name
        }

        return ModelCatalogSnapshot(
            fetchedAt: fetchedAt,
            models: models,
            hiddenModels: hiddenModels,
            knownLevels: knownLevels,
            knownDefaultLevels: knownDefaultLevels,
            knownNames: knownNames
        )
    }

    private func saveSnapshot(_ snapshot: ModelCatalogSnapshot, for engine: Engine) {
        lock.lock()
        snapshots[engine] = snapshot
        sources[engine] = .cli
        loadedFromDefaults.insert(engine)
        lock.unlock()

        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: engine.defaultsKey)
        }
    }

    private func ensureLoadedLocked(_ engine: Engine) {
        guard !loadedFromDefaults.contains(engine) else { return }
        loadedFromDefaults.insert(engine)
        guard let data = defaults.data(forKey: engine.defaultsKey) else {
            sources[engine] = .builtin
            return
        }
        guard let decoded = try? JSONDecoder().decode(ModelCatalogSnapshot.self, from: data),
              !decoded.models.isEmpty else {
            sources[engine] = .builtin
            logHandler("模型清單", "\(engine.rawValue) 快取損毀，當作無快取")
            return
        }
        snapshots[engine] = engine == .agy ? Self.normalizeAgySnapshot(decoded) : decoded
        sources[engine] = .cache
    }

    /// agy 預設強度挑選規則：所有 agy 模型（含 Neon）一律優先 high，再退回 medium 或最高可用強度；使用者仍可手動選 xhigh。
    private static func preferredAgyDefaultLevel(from orderedLevels: [String]) -> String? {
        if orderedLevels.contains("high") { return "high" }
        if orderedLevels.contains("medium") { return "medium" }
        return orderedLevels.last
    }

    /// 讀舊磁碟快取時重新套用目前的 agy 預設強度挑選規則（例如舊代表 id 為 xhigh → 改為 high），
    /// 保留完整 levels 與 allIDs，不影響使用者手動選 xhigh 與既有聊天室存檔。
    private static func normalizeAgySnapshot(_ snapshot: ModelCatalogSnapshot) -> ModelCatalogSnapshot {
        let normalizedModels = snapshot.models.map(normalizeAgyModel)
        var knownDefaultLevels = snapshot.knownDefaultLevels
        for item in normalizedModels {
            let base = AgyBridge.base(item.id)
            if let def = item.defaultLevel {
                knownDefaultLevels[base] = def
            } else if item.levels.isEmpty {
                knownDefaultLevels.removeValue(forKey: base)
            }
        }
        return ModelCatalogSnapshot(
            fetchedAt: snapshot.fetchedAt,
            models: normalizedModels,
            hiddenModels: snapshot.hiddenModels,
            knownLevels: snapshot.knownLevels,
            knownDefaultLevels: knownDefaultLevels,
            knownNames: snapshot.knownNames
        )
    }

    private static func normalizeAgyModel(_ item: CatalogModel) -> CatalogModel {
        guard !item.levels.isEmpty, !AgyBridge.fixedModels.contains(item.id) else {
            return item
        }
        var levelToID: [String: String] = [:]
        var fallbackBase = extractAgyLevel(item.id)?.base
        if let allIDs = item.allIDs {
            for cid in allIDs {
                if let extracted = extractAgyLevel(cid) {
                    levelToID[extracted.level] = cid
                    if fallbackBase == nil { fallbackBase = extracted.base }
                }
            }
        }
        let extraLevels = item.levels.filter { !agyLevelOrder.contains($0) }
        let orderedLevels = agyLevelOrder.filter { item.levels.contains($0) } + extraLevels
        guard let base = fallbackBase,
              let defaultLv = preferredAgyDefaultLevel(from: orderedLevels) else {
            return item
        }
        let representativeID = levelToID[defaultLv] ?? "\(base)-\(defaultLv)"
        let resolvedAllIDs = item.allIDs ?? orderedLevels.map { "\(base)-\($0)" }
        return CatalogModel(
            id: representativeID,
            name: item.name,
            levels: orderedLevels,
            defaultLevel: defaultLv,
            visibility: item.visibility,
            priority: item.priority,
            allIDs: resolvedAllIDs
        )
    }

    private func snapshot(for engine: Engine) -> ModelCatalogSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked(engine)
        return snapshots[engine]
    }

    func source(for engine: Engine) -> ModelCatalogSource {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked(engine)
        return sources[engine] ?? .builtin
    }

    // MARK: - 查詢介面（Codex）

    static var builtinCodexModels: [CatalogModel] {
        CodexBridge.builtinModels.map { m in
            CatalogModel(
                id: m.id,
                name: m.name,
                levels: CodexBridge.builtinLevels(for: m.id),
                defaultLevel: CodexBridge.builtinDefaultLevel(for: m.id),
                visibility: "list",
                priority: nil,
                allIDs: nil
            )
        }
    }

    var codexModels: [CatalogModel] {
        if let snap = snapshot(for: .codex), !snap.models.isEmpty {
            return snap.models
        }
        return Self.builtinCodexModels
    }

    var codexHiddenModels: [CatalogModel] {
        snapshot(for: .codex)?.hiddenModels ?? []
    }

    func codexLevels(for modelID: String) -> [String] {
        if let snap = snapshot(for: .codex) {
            if let hit = snap.models.first(where: { $0.id == modelID }) { return hit.levels }
            if let hit = snap.hiddenModels.first(where: { $0.id == modelID }) { return hit.levels }
            if let cached = snap.knownLevels[modelID] { return cached }
        }
        return CodexBridge.builtinLevels(for: modelID)
    }

    func codexDefaultLevel(for modelID: String) -> String {
        if let snap = snapshot(for: .codex) {
            if let hit = snap.models.first(where: { $0.id == modelID }), let def = hit.defaultLevel { return def }
            if let hit = snap.hiddenModels.first(where: { $0.id == modelID }), let def = hit.defaultLevel { return def }
            if let cached = snap.knownDefaultLevels[modelID] { return cached }
        }
        return CodexBridge.builtinDefaultLevel(for: modelID)
    }

    func codexName(for modelID: String) -> String {
        if let snap = snapshot(for: .codex) {
            if let hit = snap.models.first(where: { $0.id == modelID }) { return hit.name }
            if let hit = snap.hiddenModels.first(where: { $0.id == modelID }) { return hit.name }
            if let cached = snap.knownNames[modelID] { return cached }
        }
        return CodexBridge.builtinModels.first(where: { $0.id == modelID })?.name ?? modelID
    }

    // MARK: - 查詢介面（agy）

    static var builtinAgyModels: [CatalogModel] {
        AgyBridge.builtinModels.map { m in
            let levels = AgyBridge.builtinLevels(for: m.id)
            let base = AgyBridge.base(m.id)
            let allIDs = levels.isEmpty ? [m.id] : levels.map { "\(base)-\($0)" }
            return CatalogModel(
                id: m.id,
                name: m.name,
                levels: levels,
                defaultLevel: AgyBridge.level(m.id),
                visibility: nil,
                priority: nil,
                allIDs: allIDs
            )
        }
    }

    var agyModels: [CatalogModel] {
        if let snap = snapshot(for: .agy), !snap.models.isEmpty {
            return snap.models
        }
        return Self.builtinAgyModels
    }

    /// agy 清單內所有完整 id（含所有強度尾碼，供 CommanderEngine allowed 檢查）。
    var agyAllowedIDs: [String] {
        var out: [String] = []
        var seen: Set<String> = []
        for item in agyModels {
            let ids = item.allIDs ?? [item.id]
            for id in ids where seen.insert(id).inserted {
                out.append(id)
            }
        }
        return out
    }

    func agyLevels(for modelID: String) -> [String] {
        if AgyBridge.fixedModels.contains(modelID) { return [] }
        let base = AgyBridge.base(modelID)
        if let snap = snapshot(for: .agy) {
            if let hit = snap.models.first(where: { AgyBridge.base($0.id) == base }) { return hit.levels }
            if let cached = snap.knownLevels[base] { return cached }
        }
        return AgyBridge.builtinLevels(for: modelID)
    }

    func agyName(for modelID: String) -> String {
        let base = AgyBridge.base(modelID)
        if let snap = snapshot(for: .agy) {
            if let hit = snap.models.first(where: { AgyBridge.base($0.id) == base }) { return hit.name }
            if let cached = snap.knownNames[base] { return cached }
        }
        return AgyBridge.builtinModels.first(where: { AgyBridge.base($0.id) == base })?.name ?? modelID
    }

    // MARK: - 已下架判斷與預設模型回退

    /// 判斷指定模型是否已不在目前可用清單中（不自動修改聊天室 model，只供 UI 標示「已下架」）。
    func isDeprecated(engine: Engine, modelID: String) -> Bool {
        switch engine {
        case .codex:
            return !codexModels.contains(where: { $0.id == modelID })
        case .agy:
            if agyAllowedIDs.contains(modelID) { return false }
            let base = AgyBridge.base(modelID)
            return !agyModels.contains(where: { AgyBridge.base($0.id) == base })
        }
    }

    /// 預設模型若不在可用清單中，改取清單第一項並寫 EventLog（SPEC §4／Q10 a）。
    func resolvedDefaultModelID(for engine: Engine, preferred: String) -> String {
        switch engine {
        case .codex:
            let models = codexModels
            if models.contains(where: { $0.id == preferred }) { return preferred }
            if let first = models.first?.id {
                logHandler("模型清單", "codex 預設模型 \(preferred) 不在清單，改用 \(first)")
                return first
            }
            return preferred
        case .agy:
            let allowed = agyAllowedIDs
            if allowed.contains(preferred) { return preferred }
            if let first = agyModels.first?.id {
                logHandler("模型清單", "agy 預設模型 \(preferred) 不在清單，改用 \(first)")
                return first
            }
            return preferred
        }
    }

    // MARK: - 純解析函式

    /// 模型 id／slug 格式檢查：`^[a-z0-9][a-z0-9._-]*$`（小寫字母數字開頭，僅含小寫字母、數字、`.`、`_`、`-`）。
    private static func isValidModelID(_ id: String) -> Bool {
        guard let first = id.unicodeScalars.first else { return false }
        let isLowerAlphaNum: (UnicodeScalar) -> Bool = { s in
            (s.value >= 0x61 && s.value <= 0x7A) || (s.value >= 0x30 && s.value <= 0x39)
        }
        guard isLowerAlphaNum(first) else { return false }
        return id.unicodeScalars.allSatisfy { s in
            isLowerAlphaNum(s) || s.value == 0x2E || s.value == 0x5F || s.value == 0x2D
        }
    }

    private static let reservedAgyModelIDs: Set<String> = ["id", "model", "name"]

    /// agy 模型 id 檢查：須符合基本 id 格式、拒絕表頭關鍵字，且至少包含一個 `-`。
    private static func isValidAgyModelID(_ id: String) -> Bool {
        guard isValidModelID(id) else { return false }
        guard !reservedAgyModelIDs.contains(id) else { return false }
        return id.contains("-")
    }

    /// 解析 `codex debug models` 的 JSON 輸出。
    /// 只把 `visibility == "list"` 放入 `listed`（主選單），其餘放入 `hidden`；若 `listed` 為空回傳 nil（視同失敗）。
    static func parseCodexModels(_ output: String) -> (listed: [CatalogModel], hidden: [CatalogModel])? {
        guard let root = decodeJSONObject(from: output),
              let rawModels = root["models"] as? [[String: Any]],
              !rawModels.isEmpty else {
            return nil
        }

        struct IndexedEntry {
            let index: Int
            let model: CatalogModel
        }

        var listedEntries: [IndexedEntry] = []
        var hiddenEntries: [IndexedEntry] = []

        for (idx, item) in rawModels.enumerated() {
            guard let rawSlug = item["slug"] as? String else { continue }
            let slug = rawSlug.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidModelID(slug) else { continue }

            let rawName = (item["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (rawName?.isEmpty == false ? rawName! : slug)
            let visibility = ((item["visibility"] as? String) ?? "list")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()

            let rawDefault = (item["default_reasoning_level"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let defaultLevel = (rawDefault?.isEmpty == false) ? rawDefault : nil

            let hasSupportedLevelsKey: Bool
            var levels: [String] = []
            if let supported = item["supported_reasoning_levels"] as? [[String: Any]] {
                hasSupportedLevelsKey = true
                for entry in supported {
                    guard let effort = (entry["effort"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased(),
                        !effort.isEmpty,
                        !levels.contains(effort) else { continue }
                    levels.append(effort)
                }
            } else if let supported = item["supported_reasoning_levels"] as? [String] {
                hasSupportedLevelsKey = true
                for raw in supported {
                    let effort = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !effort.isEmpty, !levels.contains(effort) { levels.append(effort) }
                }
            } else if let supported = item["supported_reasoning_levels"] as? [Any], supported.isEmpty {
                hasSupportedLevelsKey = true
            } else {
                hasSupportedLevelsKey = false
            }

            let resolvedLevels = hasSupportedLevelsKey ? levels : CodexBridge.builtinLevels(for: slug)
            let resolvedDefaultLevel: String?
            if resolvedLevels.isEmpty {
                resolvedDefaultLevel = nil
            } else if let def = defaultLevel, resolvedLevels.contains(def) {
                resolvedDefaultLevel = def
            } else if !hasSupportedLevelsKey {
                let builtinDef = CodexBridge.builtinDefaultLevel(for: slug)
                if resolvedLevels.contains(builtinDef) {
                    resolvedDefaultLevel = builtinDef
                } else if resolvedLevels.contains("medium") {
                    resolvedDefaultLevel = "medium"
                } else {
                    resolvedDefaultLevel = resolvedLevels[resolvedLevels.count / 2]
                }
            } else if resolvedLevels.contains("medium") {
                resolvedDefaultLevel = "medium"
            } else {
                resolvedDefaultLevel = resolvedLevels[resolvedLevels.count / 2]
            }

            let priority = (item["priority"] as? NSNumber)?.intValue
            let model = CatalogModel(
                id: slug,
                name: name,
                levels: resolvedLevels,
                defaultLevel: resolvedDefaultLevel,
                visibility: visibility,
                priority: priority,
                allIDs: nil
            )
            if visibility == "list" {
                listedEntries.append(IndexedEntry(index: idx, model: model))
            } else {
                hiddenEntries.append(IndexedEntry(index: idx, model: model))
            }
        }

        guard !listedEntries.isEmpty else { return nil }

        let sortByPriorityThenOrder: (IndexedEntry, IndexedEntry) -> Bool = { a, b in
            switch (a.model.priority, b.model.priority) {
            case let (pa?, pb?) where pa != pb:
                return pa < pb
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return a.index < b.index
            }
        }

        let listed = listedEntries.sorted(by: sortByPriorityThenOrder).map(\.model)
        let hidden = hiddenEntries.sorted(by: sortByPriorityThenOrder).map(\.model)
        return (listed: listed, hidden: hidden)
    }

    private static func decodeJSONObject(from output: String) -> [String: Any]? {
        if let data = output.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        guard let start = output.firstIndex(of: "{"),
              let end = output.lastIndex(of: "}"),
              start < end else {
            return nil
        }
        let slice = String(output[start...end])
        guard let data = slice.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    /// 解析 `agy models` 輸出：
    /// 忽略不含 TAB 的行；排除 `gemini-pro-orchestrator-*`；同基底合併並依 low→medium→high→xhigh 排序；
    /// 固定型模型維持固定行為；同系列按版本號大者在前（新款在前舊款在後），版本相同維持 CLI 順序。
    static func parseAgyModels(_ output: String) -> [CatalogModel]? {
        struct Group {
            let base: String
            let firstOrder: Int
            var name: String
            var isFixed: Bool
            var levelToID: [String: String] = [:]
            var fixedID: String?
        }

        var groupOrder: [String] = []
        var groups: [String: Group] = [:]
        var lineIndex = 0

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard columns.count >= 2 else { continue }
            let id = String(columns[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rawName = String(columns[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidAgyModelID(id) else { continue }

            let lowerID = id.lowercased()
            if lowerID == "gemini-pro-orchestrator" || lowerID.hasPrefix("gemini-pro-orchestrator-") {
                continue
            }

            let cleanedName = stripAgyEffortSuffix(rawName.isEmpty ? id : rawName)
            let isFixedModel = AgyBridge.fixedModels.contains(id)
            let extracted = isFixedModel ? nil : extractAgyLevel(id)
            let baseKey = extracted?.base ?? id

            if var existing = groups[baseKey] {
                if let lv = extracted?.level {
                    existing.levelToID[lv] = id
                    existing.isFixed = false
                } else {
                    existing.fixedID = id
                }
                if existing.name.isEmpty, !cleanedName.isEmpty {
                    existing.name = cleanedName
                }
                groups[baseKey] = existing
            } else {
                var group = Group(
                    base: baseKey,
                    firstOrder: lineIndex,
                    name: cleanedName.isEmpty ? baseKey : cleanedName,
                    isFixed: extracted == nil
                )
                if let lv = extracted?.level {
                    group.levelToID[lv] = id
                } else {
                    group.fixedID = id
                }
                groups[baseKey] = group
                groupOrder.append(baseKey)
            }
            lineIndex += 1
        }

        guard !groupOrder.isEmpty else { return nil }

        // 依系列首次出現順序分組，同系列內按版本號大者在前（新款在前舊款在後），同版本維持 CLI 順序。
        var familyOrder: [String] = []
        var byFamily: [String: [Group]] = [:]
        for key in groupOrder {
            guard let group = groups[key] else { continue }
            let fam = agyFamilyPrefix(group.base)
            if byFamily[fam] == nil { familyOrder.append(fam) }
            byFamily[fam, default: []].append(group)
        }

        var sortedGroups: [Group] = []
        for fam in familyOrder {
            let items = (byFamily[fam] ?? []).sorted { a, b in
                let va = agyVersionNumbers(a.base)
                let vb = agyVersionNumbers(b.base)
                let cmp = compareVersion(va, vb)
                if cmp != 0 {
                    return cmp > 0
                }
                return a.firstOrder < b.firstOrder
            }
            sortedGroups.append(contentsOf: items)
        }

        let models: [CatalogModel] = sortedGroups.compactMap { group in
            if group.isFixed || group.levelToID.isEmpty {
                let id = group.fixedID ?? group.base
                return CatalogModel(
                    id: id,
                    name: group.name,
                    levels: [],
                    defaultLevel: nil,
                    visibility: nil,
                    priority: nil,
                    allIDs: [id]
                )
            }
            let orderedLevels = agyLevelOrder.filter { group.levelToID[$0] != nil }
            guard let defaultLv = preferredAgyDefaultLevel(from: orderedLevels) else { return nil }
            let representativeID = group.levelToID[defaultLv] ?? "\(group.base)-\(defaultLv)"
            let allIDs = orderedLevels.compactMap { group.levelToID[$0] }
            return CatalogModel(
                id: representativeID,
                name: group.name,
                levels: orderedLevels,
                defaultLevel: defaultLv,
                visibility: nil,
                priority: nil,
                allIDs: allIDs
            )
        }

        return models.isEmpty ? nil : models
    }

    private static func extractAgyLevel(_ id: String) -> (base: String, level: String)? {
        let lower = id.lowercased()
        for lv in agyLevelOrder where lower.hasSuffix("-" + lv) {
            let base = String(id.dropLast(lv.count + 1))
            guard !base.isEmpty else { return nil }
            return (base, lv)
        }
        return nil
    }

    /// 只去除顯示名尾部的 `(Low)`／`(Medium)`／`(High)`／`(XHigh)`，不動其他括號（例如變體名）。
    static func stripAgyEffortSuffix(_ rawName: String) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = #"\s*\((low|medium|high|xhigh)\)\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return trimmed
        }
        let ns = trimmed as NSString
        let range = NSRange(location: 0, length: ns.length)
        let stripped = regex.stringByReplacingMatches(in: trimmed, options: [], range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? trimmed : stripped
    }

    private static func agyFamilyPrefix(_ baseID: String) -> String {
        let parts = baseID.lowercased().split(separator: "-")
        var prefix: [Substring] = []
        for part in parts {
            if part.first?.isNumber == true { break }
            prefix.append(part)
        }
        return prefix.isEmpty ? baseID.lowercased() : prefix.joined(separator: "-")
    }

    private static func agyVersionNumbers(_ baseID: String) -> [Int] {
        let parts = baseID.lowercased().split(separator: "-")
        var numbers: [Int] = []
        var started = false
        for part in parts {
            let pieces = part.split(separator: ".")
            if !pieces.isEmpty && pieces.allSatisfy({ Int($0) != nil }) {
                started = true
                numbers.append(contentsOf: pieces.compactMap { Int($0) })
            } else if started {
                break
            }
        }
        return numbers
    }

    private static func compareVersion(_ a: [Int], _ b: [Int]) -> Int {
        let count = max(a.count, b.count)
        for i in 0..<count {
            let va = i < a.count ? a[i] : 0
            let vb = i < b.count ? b[i] : 0
            if va != vb { return va > vb ? 1 : -1 }
        }
        return 0
    }

    // MARK: - 預設 CLI 執行器

    static func resolveExecutablePath(_ command: String) -> String? {
        let fm = FileManager.default
        if command.contains("/") {
            return fm.isExecutableFile(atPath: command) ? command : nil
        }
        let home = fm.homeDirectoryForCurrentUser.path
        let envPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        let searchPaths = envPaths + ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        for dir in searchPaths where !dir.isEmpty {
            let full = (dir as NSString).appendingPathComponent(command)
            if fm.isExecutableFile(atPath: full) { return full }
        }
        return nil
    }

    private struct ProcessIdentity: Equatable {
        let pid: pid_t
        let startSec: UInt64
        let startUsec: UInt64
    }

    private static func processIdentity(for pid: pid_t) -> ProcessIdentity? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let written = withUnsafeMutablePointer(to: &info) { ptr in
            proc_pidinfo(Int32(pid), Int32(PROC_PIDTBSDINFO), 0, UnsafeMutableRawPointer(ptr), size)
        }
        guard written == size else { return nil }
        return ProcessIdentity(
            pid: pid,
            startSec: info.pbi_start_tvsec,
            startUsec: info.pbi_start_tvusec
        )
    }

    private final class PipeCollector: @unchecked Sendable {
        private let handle: FileHandle
        private let lock = NSLock()
        private var buffer = Data()
        private var closed = false
        private var eofSignaled = false
        private let eofGroup: DispatchGroup

        init(handle: FileHandle, eofGroup: DispatchGroup) {
            self.handle = handle
            self.eofGroup = eofGroup
            eofGroup.enter()
            handle.readabilityHandler = { [weak self] fh in
                self?.handleReadable(fh)
            }
        }

        private func handleReadable(_ fh: FileHandle) {
            var reachedEOF = false
            lock.lock()
            if !closed {
                let chunk = fh.availableData   // 只取目前讀得到的（read(upToCount:) 會等滿指定長度或 EOF，孫程序握著管子時會卡到它結束）
                if chunk.isEmpty {
                    reachedEOF = true
                } else {
                    buffer.append(chunk)
                }
            }
            lock.unlock()

            if reachedEOF {
                fh.readabilityHandler = nil
                lock.lock()
                signalEOFIfNeededLocked()
                lock.unlock()
            }
        }

        private func signalEOFIfNeededLocked() {
            guard !eofSignaled else { return }
            eofSignaled = true
            eofGroup.leave()
        }

        func stopAndClose() -> Data {
            handle.readabilityHandler = nil
            lock.lock()
            if !closed {
                // 程序結束後管子裡還沒被 handler 讀走的尾段：改非阻塞讀乾淨再關（孫程序握著管子時不會等 EOF）
                let fd = handle.fileDescriptor
                let flags = fcntl(fd, F_GETFL)
                if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
                var chunk = [UInt8](repeating: 0, count: 65_536)
                while true {
                    let n = read(fd, &chunk, chunk.count)
                    if n > 0 { buffer.append(contentsOf: chunk.prefix(n)) } else { break }
                }
                closed = true
                try? handle.close()
                signalEOFIfNeededLocked()
            }
            let captured = buffer
            lock.unlock()
            return captured
        }
    }

    /// 供背景 CLI 子程序使用的環境變數：確保 PATH 最前方包含 `~/.local/bin`、`/opt/homebrew/bin`、`/usr/local/bin`（去重並保留原 PATH）。
    static func cliEnvironment(base: [String: String], home: String) -> [String: String] {
        var env = base
        var required: [String] = []
        let trimmedHome = home.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedHome.isEmpty {
            required.append((trimmedHome as NSString).appendingPathComponent(".local/bin"))
        }
        required.append(contentsOf: ["/opt/homebrew/bin", "/usr/local/bin"])

        let existing = (base["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
            .filter { !$0.isEmpty }

        var seen: Set<String> = []
        var merged: [String] = []
        // 原本的 PATH 在前：不讓 ~/.local/bin 之類使用者目錄蓋過系統版 node／git；缺的目錄補在後面
        for dir in existing + required {
            if seen.insert(dir).inserted {
                merged.append(dir)
            }
        }
        env["PATH"] = merged.joined(separator: ":")
        return env
    }

    static func defaultCLIRunner(executable: String, arguments: [String], timeout: TimeInterval) -> ModelCatalogCLIResult {
        guard let resolvedPath = resolveExecutablePath(executable) else {
            return .notInstalled
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: resolvedPath)
        process.arguments = arguments

        let baseEnv = ExternalServerLauncher.environmentDictionary(from: Workspace.environment())
        let home = baseEnv["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        process.environment = cliEnvironment(base: baseEnv, home: home)

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice

        let eofGroup = DispatchGroup()
        let outCollector = PipeCollector(handle: outPipe.fileHandleForReading, eofGroup: eofGroup)
        let errCollector = PipeCollector(handle: errPipe.fileHandleForReading, eofGroup: eofGroup)

        let doneSema = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in doneSema.signal() }

        do {
            try process.run()
        } catch {
            _ = outCollector.stopAndClose()
            _ = errCollector.stopAndClose()
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            return .failed(exitCode: -1, detail: error.localizedDescription)
        }

        let pid = process.processIdentifier
        let initialIdentity = processIdentity(for: pid)

        let waitResult = doneSema.wait(timeout: .now() + max(0.1, timeout))
        if waitResult == .timedOut {
            let expectedIdentity = initialIdentity ?? processIdentity(for: pid)
            process.terminate()
            if doneSema.wait(timeout: .now() + 3) == .timedOut {
                if let expectedIdentity,
                   process.isRunning,
                   processIdentity(for: pid) == expectedIdentity {
                    _ = Darwin.kill(pid, SIGKILL)
                    _ = doneSema.wait(timeout: .now() + 0.5)
                }
            }
            _ = outCollector.stopAndClose()
            _ = errCollector.stopAndClose()
            return .timedOut
        }

        process.waitUntilExit()
        _ = eofGroup.wait(timeout: .now() + 0.5)
        let capturedOut = outCollector.stopAndClose()
        let capturedErr = errCollector.stopAndClose()

        let stdout = String(decoding: capturedOut, as: UTF8.self)
        let stderr = String(decoding: capturedErr, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if process.terminationStatus != 0 {
            let detail = stderr.isEmpty
                ? stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                : stderr
            return .failed(exitCode: process.terminationStatus, detail: String(detail.prefix(200)))
        }
        return .success(stdout)
    }
}
