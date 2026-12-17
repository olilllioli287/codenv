import Foundation

/// 外部 OpenAI 相容伺服器上的單一模型資訊（由 GET <base>/models 解析）。
struct ExternalServerModel: Codable, Equatable {
    let rawID: String
    let contextLength: Int?
    let ownedBy: String?

    var catalogID: String { ExternalModelServer.externalModelID(from: rawID) }
    /// 顯示用短名（只用在畫面；識別一律用 rawID／catalogID，state.json 存的是 local:mlx:ext:<rawID>，不可變）。
    var displayName: String { ExternalModelServer.shortDisplayName(rawID: rawID) }
}

/// 拒絕所有 HTTP redirect 的專用 TaskDelegate（防止本機 loopback 端點 30x 導向外網）。
final class ExternalServerNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// 本機外部 OpenAI 相容伺服器（預設 Strata `http://127.0.0.1:8080/v1`）的模型偵測與設定驗證。
/// 啟動時偵測一次、之後每 24 小時背景偵測一次（開選單不重測）；不啟動也不停止外部伺服器。
final class ExternalModelServer {
    enum Status: Equatable {
        case running
        case offline
        case invalidAddress(String)
    }

    enum FetchResult {
        case success(statusCode: Int, data: Data)
        case failure(String)
    }

    typealias Fetcher = (_ request: URLRequest) -> FetchResult

    static let externalPrefix = "ext:"
    static let defaultBaseURL = "http://127.0.0.1:8080/v1"
    static let defaultStrataPort = 8080
    static let defaultStrataPath = "/v1"
    static let defaultStrataModelID = "qwen4-35b-a3b-custom-qwen4-zhtw"
    static let cachedModelsKey = "externalModelServerCachedModels"
    static let probeTimeout: TimeInterval = 2
    static let refreshInterval: TimeInterval = 24 * 3600
    static let validContextLengthRange = 2048...10_000_000

    static var shared = ExternalModelServer(defaults: appDefaults)

    private let baseURLProvider: () -> String
    private let fetcher: Fetcher
    private let defaults: UserDefaults?
    private let logHandler: (String, String) -> Void
    private let notifyHandler: () -> Void

    private let lock = NSLock()
    private var _status: Status = .offline
    private var _models: [ExternalServerModel] = []
    private var _persistedModels: [ExternalServerModel] = []
    private var _lastCheckedAt: Date?
    private var _knownContextLengths: [String: Int] = [:]
    private let workQueue = DispatchQueue(label: "codenv.externalModelServer", qos: .utility)
    private var periodicTimer: DispatchSourceTimer?

    init(
        baseURLProvider: @escaping () -> String = { Prefs.shared.externalModelServerURL },
        fetcher: Fetcher? = nil,
        defaults: UserDefaults? = nil,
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
        self.baseURLProvider = baseURLProvider
        self.fetcher = fetcher ?? Self.defaultFetcher
        self.defaults = defaults
        self.logHandler = log
        self.notifyHandler = notify
        if let defaults,
           let data = defaults.data(forKey: Self.cachedModelsKey),
           let decoded = try? JSONDecoder().decode([ExternalServerModel].self, from: data) {
            self._persistedModels = decoded
            for m in decoded {
                if let ctx = m.contextLength {
                    self._knownContextLengths[m.rawID] = ctx
                }
            }
        }
    }

    deinit {
        periodicTimer?.cancel()
    }

    // MARK: - 前綴工具

    static func isExternalModelID(_ id: String?) -> Bool {
        guard let id else { return false }
        return id.hasPrefix(externalPrefix) && id.count > externalPrefix.count
    }

    /// 外部模型的短名：
    /// - 已知的繁中 Qwen4 版本（id 含 qwen4 與 zhtw）→「Qwen4 繁中」
    /// - 其餘：去掉 `-custom` 之後的尾巴，取前兩段、首字大寫、尺寸（35b）轉大寫，例如 qwen4-35b-a3b-custom-x →「Qwen4 35B」
    /// 完整 id 另放在選單提示與模型按鈕的滑鼠提示裡。
    static func shortDisplayName(rawID: String) -> String {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rawID }
        let lower = trimmed.lowercased()
        if lower.contains("qwen4"), lower.contains("zhtw") { return "Qwen4 繁中" }
        var head = trimmed
        if let r = trimmed.range(of: "-custom", options: .caseInsensitive) { head = String(trimmed[trimmed.startIndex..<r.lowerBound]) }
        let tokens = head.split(separator: "-").map(String.init).filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return rawID }
        let shown = tokens.prefix(2).enumerated().map { index, token -> String in
            let isSize = token.range(of: "^[0-9]+(\\.[0-9]+)?[bBmMkK]$", options: .regularExpression) != nil
            if isSize { return token.uppercased() }
            return index == 0 ? token.prefix(1).uppercased() + token.dropFirst() : token
        }
        return shown.joined(separator: " ")
    }

    static func rawModelID(from id: String) -> String {
        id.hasPrefix(externalPrefix) ? String(id.dropFirst(externalPrefix.count)) : id
    }

    static func externalModelID(from rawID: String) -> String {
        rawID.hasPrefix(externalPrefix) ? rawID : externalPrefix + rawID
    }

    // MARK: - Loopback 嚴格驗證與專用 URLSession 設定

    private static let allowedLoopbackHosts: Set<String> = ["127.0.0.1", "::1", "localhost"]

    /// 驗證並從驗證過的 `URLComponents` 重組外部伺服器位址（去掉尾端 `/`）。
    /// 只允許 `http://` 且 host 精確等於 `127.0.0.1`、`::1` 或 `localhost`，不得含 user／password、反斜線、內部空白、查詢參數或片段。
    static func validateLoopbackBaseURL(_ raw: String) -> Result<URL, ValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\\"),
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let components = URLComponents(string: trimmed) else {
            return .failure(.invalid(L("位址格式不正確，請填寫本機位址（例如 http://127.0.0.1:8080/v1）")))
        }
        guard components.scheme?.lowercased() == "http" else {
            return .failure(.invalid(L("只允許 http:// 本機位址，不接受 https:// 或其他協定")))
        }
        guard components.user == nil, components.password == nil else {
            return .failure(.invalid(L("位址不可包含帳號或密碼（user@）")))
        }
        guard let host = components.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")), allowedLoopbackHosts.contains(host) else {
            return .failure(.invalid(L("只允許本機 loopback 位址（127.0.0.1、::1 或 localhost），避免把對話送到外網")))
        }
        guard components.query == nil, components.fragment == nil else {
            return .failure(.invalid(L("位址不可包含查詢參數或片段（?／#）")))
        }
        var canonical = URLComponents()
        canonical.scheme = "http"
        canonical.host = host.contains(":") ? "[\(host)]" : host   // IPv6 字面值要帶方括號才組得出合法 URL
        canonical.port = components.port
        var normalizedPath = components.path
        while normalizedPath.hasSuffix("/") {
            normalizedPath.removeLast()
        }
        canonical.path = normalizedPath
        guard let rebuiltURL = canonical.url else {
            return .failure(.invalid(L("位址格式不正確，請填寫本機位址（例如 http://127.0.0.1:8080/v1）")))
        }
        return .success(rebuiltURL)
    }

    struct ValidationError: Error, Equatable {
        let message: String
        static func invalid(_ message: String) -> ValidationError { ValidationError(message: message) }
    }

    /// 供設定頁與送出路徑檢查：合法回 nil，不合規定回原因。
    static func addressProblem(_ raw: String) -> String? {
        switch validateLoopbackBaseURL(raw) {
        case .success: return nil
        case .failure(let error): return error.message
        }
    }

    /// 判定是否為預設 Strata 位址：經 loopback 驗證通過，host 為 127.0.0.1／localhost／::1、port 8080、path 去尾斜線後為 `/v1`。
    static func isDefaultStrataAddress(_ raw: String) -> Bool {
        guard case .success(let url) = validateLoopbackBaseURL(raw) else { return false }
        return isDefaultStrataURL(url)
    }

    static func isDefaultStrataURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "http",
              let host = components.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              allowedLoopbackHosts.contains(host),
              components.port == defaultStrataPort else {
            return false
        }
        var normalizedPath = components.path
        while normalizedPath.hasSuffix("/") {
            normalizedPath.removeLast()
        }
        return normalizedPath == defaultStrataPath
    }

    /// 單次探測 `<baseURL>/models`（2 秒逾時、無代理、拒絕 redirect）：回應 200 且可解析出至少 1 個模型回 true。
    static func probeModelsReady(baseURL: URL, fetcher: Fetcher? = nil) -> Bool {
        let endpoint = baseURL.appendingPathComponent("models")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = probeTimeout
        let runFetch = fetcher ?? defaultFetcher
        switch runFetch(request) {
        case .success(let statusCode, let data):
            guard statusCode == 200, let parsed = parseModels(data) else { return false }
            return !parsed.isEmpty
        case .failure:
            return false
        }
    }

    /// 專用設定：不走系統代理（`connectionProxyDictionary = [:]`）、不存快取與 Cookie。
    static func makeURLSessionConfiguration(timeout: TimeInterval = probeTimeout) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return config
    }

    /// 外部模型 SSE 串流專用設定：不走系統代理、不存快取與 Cookie；
    /// `timeoutIntervalForRequest` 為「未收到任何資料」的閒置時限（預設 180 秒），
    /// `timeoutIntervalForResource` 放寬至 24 小時，避免長回答（思考＋8192 token）被硬斷。
    static func makeStreamingURLSessionConfiguration(idleTimeout: TimeInterval = 300) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = idleTimeout
        config.timeoutIntervalForResource = 24 * 3600
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return config
    }

    /// 建立 `/models` 偵測實際使用的 URLSession（不走系統代理並掛載 `ExternalServerNoRedirectDelegate`）。
    static func makeProbeURLSession(timeout: TimeInterval = probeTimeout) -> URLSession {
        URLSession(
            configuration: makeURLSessionConfiguration(timeout: timeout),
            delegate: ExternalServerNoRedirectDelegate(),
            delegateQueue: nil
        )
    }

    private static func defaultFetcher(_ request: URLRequest) -> FetchResult {
        let session = makeProbeURLSession(timeout: probeTimeout)
        defer { session.finishTasksAndInvalidate() }

        let semaphore = DispatchSemaphore(value: 0)
        var outcome: FetchResult = .failure("未收到回應")
        let task = session.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error {
                outcome = .failure(error.localizedDescription)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                outcome = .failure("非 HTTP 回應")
                return
            }
            outcome = .success(statusCode: http.statusCode, data: data ?? Data())
        }
        task.resume()
        if semaphore.wait(timeout: .now() + probeTimeout + 0.5) == .timedOut {
            task.cancel()
            return .failure("逾時 \(Int(probeTimeout)) 秒")
        }
        return outcome
    }

    // MARK: - /models JSON 解析

    /// 解析 OpenAI `/models` 回應：每個 `data[].id` 轉為一筆模型；context 上限依序取 `context_length`、`max_context_length`、`limit.context`。
    static func parseModels(_ data: Data) -> [ExternalServerModel]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else {
            return nil
        }
        var seen = Set<String>()
        var out: [ExternalServerModel] = []
        for item in list {
            guard let raw = (item["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  seen.insert(raw).inserted else { continue }
            let ctx = extractContextLength(from: item)
            let ownedBy = (item["owned_by"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(ExternalServerModel(rawID: raw, contextLength: ctx, ownedBy: ownedBy))
        }
        return out
    }

    private static func extractContextLength(from item: [String: Any]) -> Int? {
        if let n = positiveInt(item["context_length"]) { return n }
        if let n = positiveInt(item["max_context_length"]) { return n }
        if let limit = item["limit"] as? [String: Any], let n = positiveInt(limit["context"]) { return n }
        return nil
    }

    private static func positiveInt(_ value: Any?) -> Int? {
        guard let num = value as? NSNumber else { return nil }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        let d = num.doubleValue
        guard d.isFinite,
              d >= Double(validContextLengthRange.lowerBound),
              d <= Double(validContextLengthRange.upperBound),
              floor(d) == d else {
            return nil
        }
        let i = Int(d)
        return validContextLengthRange.contains(i) ? i : nil
    }

    // MARK: - 狀態查詢

    var status: Status {
        lock.lock(); defer { lock.unlock() }
        return _status
    }

    var models: [ExternalServerModel] {
        lock.lock(); defer { lock.unlock() }
        return _models
    }

    var lastCheckedAt: Date? {
        lock.lock(); defer { lock.unlock() }
        return _lastCheckedAt
    }

    /// 驗證後的外部伺服器 base URL（不合 loopback 規定時回 nil）。
    var validatedBaseURL: URL? {
        switch Self.validateLoopbackBaseURL(baseURLProvider()) {
        case .success(let url): return url
        case .failure: return nil
        }
    }

    /// 目前設定的位址是否為預設 Strata 位址（供選單與自動啟動器共用）。
    var isDefaultStrataAddress: Bool {
        Self.isDefaultStrataAddress(baseURLProvider())
    }

    /// 選單可顯示的模型清單：
    /// - 線上時回傳即時清單；
    /// - 離線時優先回傳上次成功清單（記憶體或 appDefaults 持久化）；從沒成功過且位址為預設 Strata 時回傳內建 id；
    /// - 位址不合法時回傳空陣列。
    var selectableModels: [ExternalServerModel] {
        let isDefault = isDefaultStrataAddress
        lock.lock()
        let currentStatus = _status
        let live = _models
        let persisted = _persistedModels
        lock.unlock()
        switch currentStatus {
        case .running:
            return live
        case .invalidAddress:
            return []
        case .offline:
            if !live.isEmpty { return live }
            if !persisted.isEmpty { return persisted }
            if isDefault {
                return [ExternalServerModel(rawID: Self.defaultStrataModelID, contextLength: nil, ownedBy: "strata")]
            }
            return []
        }
    }

    /// 查詢外部模型的 context 上限（支援帶 `ext:` 或原始 id）。
    func contextLength(for modelID: String) -> Int? {
        let raw = Self.rawModelID(from: modelID)
        lock.lock(); defer { lock.unlock() }
        if let live = _models.first(where: { $0.rawID == raw })?.contextLength { return live }
        return _knownContextLengths[raw]
    }

    /// 已選的外部模型是否不在目前清單中（只有伺服器成功回清單且不含該 id 才算；未偵測或離線一律不算）。
    func isDeprecated(_ modelID: String) -> Bool {
        guard Self.isExternalModelID(modelID) else { return false }
        let raw = Self.rawModelID(from: modelID)
        lock.lock(); defer { lock.unlock() }
        guard _lastCheckedAt != nil, _status == .running else { return false }
        return !_models.contains(where: { $0.rawID == raw })
    }

    // MARK: - 啟動與排程（啟動一次＋每 24 小時一次，開選單不重測）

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
    }

    func refreshNow(now: Date = Date(), completion: (() -> Void)? = nil) {
        refreshIfNeeded(isLaunch: false, force: true, now: now, completion: completion)
    }

    func refreshIfNeeded(isLaunch: Bool = false, force: Bool = false, now: Date = Date(), completion: (() -> Void)? = nil) {
        workQueue.async { [weak self] in
            self?.refreshSync(isLaunch: isLaunch, force: force, now: now)
            if let completion {
                DispatchQueue.main.async { completion() }
            }
        }
    }

    /// 同步執行一次偵測（供背景佇列與單元測試使用）。
    func refreshSync(isLaunch: Bool = false, force: Bool = false, now: Date = Date()) {
        lock.lock()
        let last = _lastCheckedAt
        let shouldRun: Bool
        if force || isLaunch || last == nil {
            shouldRun = true
        } else if let last {
            shouldRun = now.timeIntervalSince(last) >= Self.refreshInterval
        } else {
            shouldRun = true
        }
        lock.unlock()
        guard shouldRun else { return }

        let rawBaseURL: String
        if Thread.isMainThread {
            rawBaseURL = baseURLProvider()
        } else {
            rawBaseURL = DispatchQueue.main.sync { baseURLProvider() }
        }

        let validated: URL
        switch Self.validateLoopbackBaseURL(rawBaseURL) {
        case .success(let url):
            validated = url
        case .failure(let error):
            applyResult(status: .invalidAddress(error.message), models: [], now: now)
            logHandler("外部模型", "外部伺服器位址不合規定，略過偵測（\(error.message)）")
            notifyHandler()
            return
        }

        let endpoint = validated.appendingPathComponent("models")

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.probeTimeout

        switch fetcher(request) {
        case .failure(let reason):
            applyResult(status: .offline, models: nil, now: now)
            logHandler("外部模型", "外部伺服器沒在跑（\(reason)）")
        case .success(let statusCode, let data):
            guard statusCode == 200 else {
                applyResult(status: .offline, models: nil, now: now)
                logHandler("外部模型", "外部伺服器沒在跑（HTTP \(statusCode)）")
                break
            }
            guard let parsed = Self.parseModels(data) else {
                applyResult(status: .offline, models: nil, now: now)
                logHandler("外部模型", "外部伺服器沒在跑（/models 回應格式無法解析）")
                break
            }
            applyResult(status: .running, models: parsed, now: now)
            logHandler("外部模型", "外部伺服器偵測完成（\(parsed.count) 個模型）")
        }
        notifyHandler()
    }

    private func applyResult(status: Status, models: [ExternalServerModel]?, now: Date) {
        var toPersist: [ExternalServerModel]?
        lock.lock()
        _status = status
        if let models {
            _models = models
            for m in models {
                if let ctx = m.contextLength {
                    _knownContextLengths[m.rawID] = ctx
                }
            }
            if status == .running, !models.isEmpty {
                _persistedModels = models
                toPersist = models
            }
        }
        _lastCheckedAt = now
        lock.unlock()
        if let toPersist, let defaults, let encoded = try? JSONEncoder().encode(toPersist) {
            defaults.set(encoded, forKey: Self.cachedModelsKey)
        }
    }
}
