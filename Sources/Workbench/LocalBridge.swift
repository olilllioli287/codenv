import AppKit

// 本機模型（MLX）：自己開一個 mlx_lm（看得懂圖的模型用 mlx_vlm）的伺服器（CodenvLocalPython 指到的 Python 環境、Hugging Face 快取裡的模型），
// 講 OpenAI 的 chat completions 格式。這裡把它的串流翻成 Claude Code 的格式，畫面照舊。
// 跟 agy／Codex／Copilot 不一樣：沒有別人幫忙跑工具，讀檔、寫檔、改檔、跑指令都是這裡自己做（權限卡也是這裡發）；
// 對話也是這裡自己記（每次把整段送過去，伺服器有前綴快取，不會每次重算）。
// 伺服器整個 App 共用一個（模型吃 13～15 GB 記憶體），閒置 15 分鐘自動關掉，下一則訊息再開。
// 截斷回覆的工具安全閘與工具回合間插話參考 earendil-works/pi packages/agent/src/agent-loop.ts（MIT，Mario Zechner，2025），依本機 Bridge 生命週期改寫。

final class LocalServer {
    static let shared = LocalServer()
    static let python = Edition.localPython ?? "/nonexistent/python"   // 沒設＝這台沒有本機模型的環境（選單不列、不啟動）
    static let omlxPython = Edition.omlxPython ?? "/nonexistent/omlx-python"
    /// 測試 App 用另一個埠，不跟正式版搶
    var port: Int { Self.port(isTestMode: appDefaults !== UserDefaults.standard) }
    static func port(isTestMode: Bool) -> Int { isTestMode ? 8792 : 8790 }
    var base: String { "http://127.0.0.1:\(port)" }

    private var process: Process?
    private var stoppingProcess: Process?
    private var stoppingPID: pid_t?
    private(set) var model: String?
    private var ready = false
    private var waiters: [(String?) -> Void] = []
    private var users = 0                   // 正在用的（一輪還沒做完的）
    private var idle: Timer?
    private var logTail = ""
    var isReady: Bool { ready && process?.isRunning == true }

    /// --local-model-orphan-probe 專用：只用隔離 state-dir 下的 fake oMLX Python，啟動同一 launcher 後由考卷 kill -9 測試 App。
    func startOmlxParentWatchProbe(output: URL) {
        let args = CommandLine.arguments
        guard args.contains("--state-dir"), appDefaults !== UserDefaults.standard,
              let stateIndex = args.firstIndex(of: "--state-dir"), stateIndex + 1 < args.count,
              let pythonIndex = args.firstIndex(of: "--test-omlx-python"), pythonIndex + 1 < args.count,
              isTestProbeOutput(output, inside: URL(fileURLWithPath: args[stateIndex + 1], isDirectory: true)),
              isTestProbeOutput(URL(fileURLWithPath: Self.omlxPython), inside: URL(fileURLWithPath: args[stateIndex + 1], isDirectory: true)),
              LocalBridge.info("mlx-community/Inkling-2-Mini-oQ3e-mtp").engine == .omlx,
              LocalBridge.available.contains(where: { $0.id == "mlx-community/Inkling-2-Mini-oQ3e-mtp" }),
              FileManager.default.isExecutableFile(atPath: Self.omlxPython) else { return }

        let model = "mlx-community/Inkling-2-Mini-oQ3e-mtp"
        let config = LocalModelDiscovery.omlxLaunchConfiguration(cacheRoot: LocalBridge.hfHubCacheDirectory,
                                                                 basePath: LocalBridge.omlxBasePath, port: port)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: Self.omlxPython)
        child.arguments = ["-c", Self.omlxLauncher] + config.arguments
        var environment: [String: String] = [:]
        for entry in Workspace.environment() {
            if let separator = entry.firstIndex(of: "=") {
                environment[String(entry[..<separator])] = String(entry[entry.index(after: separator)...])
            }
        }
        for (key, value) in config.environment { environment[key] = value }
        child.environment = environment
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [weak self] terminated in
            DispatchQueue.main.async {
                guard let self, self.process === terminated else { return }
                self.process = nil
                self.ready = false
                self.model = nil
            }
        }
        do { try child.run() } catch {
            EventLog.log("本機模型", "父程序監看探針啟動失敗：\(error.localizedDescription)")
            return
        }
        process = child
        self.model = model
        ready = false
        let payload: [String: Any] = ["appPID": ProcessInfo.processInfo.processIdentifier,
                                      "omlxPID": child.processIdentifier,
                                      "port": port,
                                      "launcherStarted": true]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: output, options: .atomic)
        }
    }

    private init() {
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in self?.stop() }
    }

    /// 這個模型的伺服器開好了就 done(nil)，開不起來 done(原因)
    func ensure(_ model: String, _ done: @escaping (String?) -> Void) {
        if process?.isRunning == true, self.model == model {
            if ready { done(nil) } else { waiters.append(done) }
            return
        }
        // 一次只開得了一個本機模型：別的聊天室的模型正在回答（users 含自己這一輪，所以 > 1），不要把它半路關掉
        // 還在等埠空出來、準備開別的模型的（process 還是 nil，只有 launching）也算
        if let other = (process?.isRunning == true ? self.model : nil) ?? launching, other != model, users > 1 {
            done(L("另一個聊天室的 \(LocalBridge.name(other)) 正在回答。本機模型一次只能開一個，等它答完再送"))
            return
        }
        // 正在等埠空出來、準備開同一個模型：跟著等，不要再開第二個
        if launching == model { waiters.append(done); return }
        stop()
        launching = model
        waiters = [done]
        // 埠已經有別的程式在聽（可能是上次沒關掉的、或別的服務）：不開，也不去問它——它只要回 200 就會被當成自己的伺服器，對話就送到它那裡了。
        // 自己剛收到 SIGTERM 的上一個伺服器還在收尾，最多等 12 秒讓它放掉埠。
        let port = self.port
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var busy = true
            for _ in 0..<60 {
                if !Self.portAnswers(port) { busy = false; break }
                Thread.sleep(forTimeInterval: 0.2)
            }
            DispatchQueue.main.async {
                guard let self, self.launching == model else { return }
                if busy, let pid = self.stoppingPID, self.stoppingProcess?.isRunning == true {
                    _ = kill(pid, SIGKILL)
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        var stillBusy = true
                        for _ in 0..<10 {
                            if !Self.portAnswers(port) { stillBusy = false; break }
                            Thread.sleep(forTimeInterval: 0.2)
                        }
                        DispatchQueue.main.async {
                            guard let self, self.launching == model else { return }
                            self.finishPortWait(model, port: port, busy: stillBusy)
                        }
                    }
                    return
                }
                self.finishPortWait(model, port: port, busy: busy)
            }
        }
    }

    private func finishPortWait(_ model: String, port: Int, busy: Bool) {
        guard launching == model else { return }
        launching = nil
        if busy {
            EventLog.log("本機模型", "啟動失敗：本機模型埠仍被占用（\(port)）")
            flush(L("本機模型要用的埠 \(port) 已經被別的程式占用了（可能是上次沒關掉的伺服器），先不開，免得對話送到它那裡。把它關掉再試"))
            return
        }
        guard !waiters.isEmpty else { return }
        let waiting = waiters
        waiters = []
        launch(model) { error in waiting.forEach { $0(error) } }
    }

    private var launching: String?

    /// 127.0.0.1 的這個埠現在有沒有東西在聽
    private static func portAnswers(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = in_port_t(port).bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
    }

    /// 包一層：每 2 秒看一次開它的 App 還在不在，不在了（當掉、被強制結束，收不到 willTerminate）就自己結束，不會留著吃記憶體
    private static let launcher = """
    import os, sys, threading, time, runpy
    parent = os.getppid()
    def watch():
        while True:
            time.sleep(2)
            if os.getppid() != parent: os._exit(0)
    threading.Thread(target=watch, daemon=True).start()
    mod = sys.argv[1]
    sys.argv = [mod] + sys.argv[2:]
    runpy.run_module(mod, run_name="__main__", alter_sys=True)
    """

    /// oMLX 的入口是 CLI main()，沒有可由 runpy 執行的 __main__ 模組。
    static let omlxLauncher = """
    import os, sys, threading, time
    parent = os.getppid()
    def watch():
        while True:
            time.sleep(2)
            if os.getppid() != parent: os._exit(0)
    threading.Thread(target=watch, daemon=True).start()
    from omlx.cli import main
    sys.argv = ["omlx", *sys.argv[1:]]
    main()
    """

    private func launch(_ model: String, _ done: @escaping (String?) -> Void) {
        let info = LocalBridge.info(model)
        let python = info.engine == .omlx ? Self.omlxPython : Self.python
        guard FileManager.default.isExecutableFile(atPath: python) else {
            EventLog.log("本機模型", "啟動失敗：Python 環境不可執行（\(info.engine.rawValue)）")
            done(L("找不到 \(python)（\(info.engine == .omlx ? "oMLX" : "mlx_lm／mlx_vlm") 的 Python 環境）"))
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        var args: [String]
        if info.engine == .omlx {
            let config = LocalModelDiscovery.omlxLaunchConfiguration(cacheRoot: LocalBridge.hfHubCacheDirectory,
                                                                     basePath: LocalBridge.omlxBasePath, port: port)
            args = ["-c", Self.omlxLauncher] + config.arguments
        } else if info.engine == .mlxVLM {
            // mlx_vlm 預設聽 0.0.0.0（整個網路都連得到），只開給本機
            args = ["-c", Self.launcher, "mlx_vlm.server", "--host", "127.0.0.1", "--port", "\(port)", "--model", model]
        } else {
            args = ["-c", Self.launcher, "mlx_lm", "server", "--model", model, "--host", "127.0.0.1", "--port", "\(port)", "--max-tokens", "\(max(8192, info.maxTokens ?? 8192))"]
            if let template = LocalBridge.template(model) { args += ["--chat-template", template] }
        }
        p.arguments = args
        var env: [String: String] = [:]
        for kv in Workspace.environment() { if let i = kv.firstIndex(of: "=") { env[String(kv[..<i])] = String(kv[kv.index(after: i)...]) } }
        env["HF_HUB_OFFLINE"] = "1"
        env["HF_HUB_CACHE"] = LocalBridge.hfHubCacheDirectory.path
        p.environment = env
        let err = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = err
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            let s = String(decoding: d, as: UTF8.self)
            DispatchQueue.main.async { guard let self else { return }; self.logTail = String((self.logTail + s).suffix(1500)) }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.stoppingProcess === proc {
                    self.stoppingProcess = nil
                    self.stoppingPID = nil
                    return
                }
                guard self.process === proc else { return }
                self.process = nil
                self.ready = false
                let tail = self.logTail.split(separator: "\n").suffix(3).joined(separator: "\n")
                EventLog.log("本機模型", "伺服器結束：\(tail)")
                self.flush(L("本機模型伺服器結束了：") + tail)
            }
        }
        do { try p.run() } catch {
            EventLog.log("本機模型", "啟動失敗：\(error.localizedDescription)")
            done(L("開不了本機模型伺服器：\(error.localizedDescription)"))
            return
        }
        process = p
        self.model = model
        ready = false
        waiters = [done]
        logTail = ""
        wait(p, model: model, tries: 0)
    }

    private enum ProbeResult { case retry, ready, missingTarget }

    /// 等埠開起來（模型本身第一個請求時才讀進記憶體）；oMLX 另確認有列目標模型。
    private func wait(_ p: Process, model: String, tries: Int) {
        guard process === p else { return }
        probe(model) { [weak self] result in
            guard let self, self.process === p else { return }
            switch result {
            case .ready:
                self.ready = true
                self.flush(nil)
            case .missingTarget:
                let target = LocalModelDiscovery.modelIDForOmlx(model)
                let tail = self.logTail.split(separator: "\n").suffix(3).joined(separator: "\n")
                EventLog.log("本機模型", "oMLX 就緒檢查失敗：回傳清單未含目標模型")
                self.flush(L("oMLX 已啟動，但 /v1/models 沒有目標模型 \(target)") + (tail.isEmpty ? "" : "\n" + tail))
                self.stop()
            case .retry:
                if tries > 120 {
                    let tail = self.logTail.split(separator: "\n").suffix(3).joined(separator: "\n")
                    EventLog.log("本機模型", "啟動逾時：伺服器 60 秒仍未就緒")
                    self.flush(L("本機模型伺服器 60 秒還沒開好") + (tail.isEmpty ? "" : "\n" + tail))
                    self.stop()
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.wait(p, model: model, tries: tries + 1) }
            }
        }
    }

    private func probe(_ model: String, _ done: @escaping (ProbeResult) -> Void) {
        var request = URLRequest(url: URL(string: base + "/v1/models")!)
        request.timeoutInterval = 1
        URLSession.shared.dataTask(with: request) { data, response, _ in
            var result: ProbeResult = .retry
            if (response as? HTTPURLResponse)?.statusCode == 200 {
                if LocalBridge.info(model).engine == .omlx {
                    let object = (try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: Any]
                    let ids = (object?["data"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
                    result = ids.contains(LocalModelDiscovery.modelIDForOmlx(model)) ? .ready : .missingTarget
                } else {
                    result = .ready
                }
            }
            DispatchQueue.main.async { done(result) }
        }.resume()
    }

    private func flush(_ err: String?) {
        let w = waiters
        waiters = []
        w.forEach { $0(err) }
    }

    /// 一輪開始／結束：閒著 15 分鐘就關掉，把記憶體還回去
    func begin() { users += 1; idle?.invalidate(); idle = nil }
    func beginBackgroundSummary() -> String? {
        guard isReady, users == 0, let model else { return nil }
        begin()
        return model
    }
    /// 封存摘要先借用閒置伺服器；沒有啟動中的本機對話時才開預設快取模型。
    func beginBackgroundSummary(_ done: @escaping (String?) -> Void) {
        if let model = beginBackgroundSummary() { done(model); return }
        guard users == 0, let model = LocalBridge.archiveSummaryModel(in: LocalBridge.available)?.id else {
            done(nil)
            return
        }
        begin()   // 開伺服器期間也保留名額，避免另一格換模型
        ensure(model) { [weak self] error in
            guard let self else { done(nil); return }
            if error != nil { self.end(); done(nil) }
            else { done(model) }
        }
    }
    func end() {
        users = max(0, users - 1)
        guard users == 0 else { return }
        idle?.invalidate()
        idle = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: false) { [weak self] _ in
            guard let self, self.users == 0 else { return }
            self.stop()
        }
    }

    func stop() {
        idle?.invalidate(); idle = nil
        if let p = process {
            process = nil
            if p.isRunning {
                stoppingProcess = p
                stoppingPID = p.processIdentifier
                _ = kill(p.processIdentifier, SIGTERM)
            }
        }
        launching = nil
        ready = false
        model = nil
        if !waiters.isEmpty { flush(L("本機模型伺服器被關掉了")) }
    }
}

final class LocalBridge {
    static let boltModel = "mlx-community/NVIDIA-Nemotron-3.5-Bolt-E4B-OptiQ-4bit"
    static let defaultModelID = boltModel
    private static let testHFHubCache: URL? = {
        let args = CommandLine.arguments
        guard args.contains("--state-dir"), let i = args.firstIndex(of: "--hf-hub-cache-dir"), i + 1 < args.count,
              !args[i + 1].isEmpty else { return nil }
        return URL(fileURLWithPath: args[i + 1], isDirectory: true)
    }()

    static var hfHubCacheDirectory: URL {
        if let testHFHubCache { return testHFHubCache }
        let env = ProcessInfo.processInfo.environment
        if let path = env["HF_HUB_CACHE"], !path.isEmpty { return URL(fileURLWithPath: path, isDirectory: true) }
        if let path = env["HF_HOME"], !path.isEmpty { return URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("hub", isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
    }

    /// 怎麼開關思考：lfm＝範本自己補 </think>；qwen＝enable_thinking；harmony＝reasoning_effort；none＝不提供拉桿。
    enum Think: Equatable { case lfm, qwen, harmony, none }
    struct Model {
        let id: String, name: String
        let gb: Int
        let think: Think
        let temperature: Double
        let tools: Bool
        let vision: Bool
        let engine: LocalModelDiscovery.Engine
        let maxTokens: Int?

        init(id: String, name: String, gb: Int, think: Think, temperature: Double,
             tools: Bool = true, vision: Bool = false, engine: LocalModelDiscovery.Engine? = nil, maxTokens: Int? = nil) {
            self.id = id
            self.name = name
            self.gb = gb
            self.think = think
            self.temperature = temperature
            self.tools = tools
            self.vision = vision
            self.engine = engine ?? (vision ? .mlxVLM : .mlxLM)
            self.maxTokens = maxTokens
        }
    }

    /// 已知模型覆寫表。未出現在快取中的 id 不會因此出現在選單。
    static let models: [Model] = [
        Model(id: boltModel, name: "Bolt-E4B", gb: 8, think: .qwen, temperature: 1.0),
        Model(id: "LiquidAI/LFM2.5-24B-A2B-MLX-4bit", name: "LFM2.5 24B", gb: 14, think: .lfm, temperature: 0.1),
        Model(id: "mlx-community/Qwen3-VL-30B-A3B-Instruct-4bit", name: "Qwen3-VL 30B", gb: 17, think: .none, temperature: 0.7, vision: true),
        Model(id: "mlx-community/Qwen3.5-4B-MLX-4bit", name: "Qwen3.5 4B", gb: 3, think: .qwen, temperature: 0.7, vision: true),
        Model(id: "mlx-community/gemma-3-4b-it-qat-4bit", name: "Gemma 3 4B", gb: 3, think: .none, temperature: 1.0, tools: false, vision: true),
        Model(id: "mlx-community/Ministral-3-3B-Instruct-2512-4bit", name: "Ministral 3 3B", gb: 3, think: .none, temperature: 0.15, tools: false, vision: true),
        Model(id: "MXLouis/Llama-Breeze2-3B-Instruct-Text-mlx-8Bit", name: "Breeze2 3B", gb: 4, think: .none, temperature: 0.7, tools: false),
        Model(id: "mlx-community/Inkling-2-Mini-oQ3e-mtp", name: "Inkling-2-Mini", gb: 13, think: .none,
              temperature: 1.0, tools: false, engine: .omlx, maxTokens: 8192),
    ]

    private static let discovery = LocalModelDiscovery(
        cacheRoot: hfHubCacheDirectory,
        mlxPythonPath: LocalServer.python,
        omlxPythonPath: LocalServer.omlxPython,
        knownModelIDs: Set(models.map(\.id))
    )

    static var omlxBasePath: URL {
        omlxBasePath(isTestMode: appDefaults !== UserDefaults.standard,
                     supportDirectory: { Edition.support("omlx") },
                     temporaryDirectory: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true))
    }
    static func omlxBasePath(isTestMode: Bool, supportDirectory: () -> URL, temporaryDirectory: URL) -> URL {
        if isTestMode { return temporaryDirectory.appendingPathComponent("codenv-test-local/omlx", isDirectory: true) }
        return supportDirectory()
    }

    private static var scan: LocalModelDiscovery.Result { discovery.current() }

    static func discoveredModel(_ candidate: LocalModelDiscovery.Candidate) -> Model {
        Model(id: candidate.id, name: LocalModelDiscovery.displayName(for: candidate.id), gb: candidate.gb,
              think: .none, temperature: 0.7, tools: true, vision: candidate.vision, engine: candidate.engine ?? .mlxLM)
    }

    static func defaultInfo(for id: String) -> Model {
        Model(id: id, name: LocalModelDiscovery.displayName(for: id), gb: 1, think: .none, temperature: 0.7, tools: true)
    }

    static func info(_ model: String, in candidates: [Model]) -> Model {
        if ExternalModelServer.isExternalModelID(model) {
            return Model(
                id: model,
                name: ExternalModelServer.shortDisplayName(rawID: ExternalModelServer.rawModelID(from: model)),
                gb: 0,
                think: .qwen,
                temperature: 0.7,
                tools: true,
                vision: false,
                engine: .mlxLM,
                maxTokens: nil
            )
        }
        return models.first(where: { $0.id == model })
            ?? candidates.first(where: { $0.id == model })
            ?? defaultInfo(for: model)
    }

    static func levels(_ model: String?, in candidates: [Model]) -> [String] {
        guard let model else { return [] }
        switch info(model, in: candidates).think {
        case .none: return []
        case .harmony: return ["low", "medium", "high"]
        default: return ["low", "high"]
        }
    }

    /// 快取中已完整、可辨識引擎的模型；保持原七筆覆寫順序，新模型依名稱排序。
    static var cachedModels: [Model] {
        orderedModels(from: scan.candidates)
    }

    static func orderedModels(from candidatesList: [LocalModelDiscovery.Candidate]) -> [Model] {
        let candidates = Dictionary(uniqueKeysWithValues: candidatesList.map { ($0.id, $0) })
        let known = models.compactMap { candidates[$0.id] == nil ? nil : $0 }
        let knownIDs = Set(models.map(\.id))
        let discovered = candidatesList.compactMap { candidate -> Model? in
            guard !knownIDs.contains(candidate.id), candidate.engine != nil else { return nil }
            return discoveredModel(candidate)
        }.sorted {
            let left = $0.name.lowercased(), right = $1.name.lowercased()
            return left == right ? $0.id < $1.id : left < right
        }
        return known + discovered
    }

    static var hasModelEnvironment: Bool {
        FileManager.default.isExecutableFile(atPath: LocalServer.python)
            || FileManager.default.isExecutableFile(atPath: LocalServer.omlxPython)
    }
    static var unsupported: [LocalModelDiscovery.Unsupported] {
        guard hasModelEnvironment else { return [] }
        return scan.unsupported
    }

    static func defaultModel(in candidates: [Model]) -> Model? {
        let allowed = candidates.filter { $0.engine != .omlx }
        return allowed.first { $0.id == defaultModelID } ?? allowed.first
    }
    static func archiveSummaryModel(in candidates: [Model]) -> Model? { defaultModel(in: candidates) }
    static var defaultAvailableModel: Model? { defaultModel(in: available) }
    static func resolveAvailableModel(_ requested: String) -> Model? {
        let candidates = available
        return candidates.first { $0.id == requested } ?? defaultModel(in: candidates)
    }
    static var available: [Model] {
        availableModels(from: cachedModels, canLaunch: canLaunch)
    }
    static func availableModels(from candidates: [Model], canLaunch: (LocalModelDiscovery.Engine) -> Bool) -> [Model] {
        candidates.filter { canLaunch($0.engine) }
    }
    private static func canLaunch(_ engine: LocalModelDiscovery.Engine) -> Bool {
        switch engine {
        case .mlxLM: FileManager.default.isExecutableFile(atPath: LocalServer.python)
        case .mlxVLM: FileManager.default.isExecutableFile(atPath: LocalServer.python) && hasVLM
        case .omlx: FileManager.default.isExecutableFile(atPath: LocalServer.omlxPython)
        }
    }

    /// Python 環境裡裝了 mlx_vlm（pip install mlx-vlm）；不解開 Python 的符號連結。
    static var hasVLM: Bool {
        let root = URL(fileURLWithPath: LocalServer.python).deletingLastPathComponent().deletingLastPathComponent()
        let lib = root.appendingPathComponent("lib", isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: lib.path)) ?? []).contains { name in
            name.hasPrefix("python") && FileManager.default.fileExists(atPath: lib.appendingPathComponent("\(name)/site-packages/mlx_vlm").path)
        }
    }

    static func complete(_ snapshot: URL) -> Bool { LocalModelDiscovery.complete(snapshot) }
    static func info(_ model: String) -> Model {
        info(model, in: cachedModels)
    }
    /// 思考強度：低＝直接回答（LFM 想起來很久還會鬼打牆），高＝先想再答；不會思考的模型沒有拉桿
    static func levels(_ model: String?) -> [String] {
        levels(model, in: cachedModels)
    }
    static func defaultLevel(_ model: String?) -> String? { levels(model).first }
    static func name(_ model: String) -> String { info(model).name }

    /// Hugging Face 快取裡這個模型的資料夾
    static func snapshotsDirectory(_ model: String) -> URL {
        hfHubCacheDirectory
            .appendingPathComponent("models--" + model.replacingOccurrences(of: "/", with: "--"), isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
    }
    static func snapshot(_ model: String) -> URL? {
        scan.candidates.first(where: { $0.id == model })?.snapshot
    }

    /// 模型的對話範本，加一個 enable_thinking 開關：關掉時直接補上 </think>（跳過思考）
    static func template(_ model: String) -> String? {
        guard info(model).think == .lfm, let s = snapshot(model), var t = try? String(contentsOf: s.appendingPathComponent("chat_template.jinja"), encoding: .utf8) else { return nil }
        let gen = #"{{- "<|im_start|>assistant\n<think>" -}}"#
        guard t.contains(gen) else { return nil }
        t = t.replacingOccurrences(of: gen, with: gen + #"{%- if enable_thinking is defined and not enable_thinking -%}{{- "</think>" -}}{%- endif -%}"#)
        return t
    }

    /// 自己記的 Claude 格式紀錄（給 loadHistory 讀，也拿來接回對話）；測試 App 寫到暫存資料夾
    static func transcript(for id: UUID) -> URL {
        let base = appDefaults === UserDefaults.standard
            ? Edition.support("local")
            : URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("codenv-test-local")
        return base.appendingPathComponent(id.uuidString.lowercased() + ".jsonl")
    }

    let session: UUID
    let directory: String
    let transcriptURL: URL
    let model: String
    var isExternal: Bool { ExternalModelServer.isExternalModelID(model) }
    var mode: String?
    var effort: String?
    /// 交給畫面的事件（Claude 格式）
    var emit: (([String: Any]) -> Void)?
    /// 聊天室現在的名字（每次組系統提示時問，改名下一輪就生效）
    var chatName: (() -> String?)?
    /// 可注入（供單元測試驗證外部模型不呼叫 mlx 的 LocalServer.ensure）
    var ensureLocalServer: (String, @escaping (String?) -> Void) -> Void = { LocalServer.shared.ensure($0, $1) }
    /// 可注入（供單元測試驗證外部伺服器自動啟動與取消等待）
    var ensureExternalServer: (@escaping () -> Void, @escaping (String?) -> Void) -> ExternalServerLauncher.WaiterToken = { onStarting, done in
        ExternalServerLauncher.shared.ensureRunning(onStarting: onStarting, done: done)
    }
    var cancelExternalServerWaiter: (ExternalServerLauncher.WaiterToken) -> Void = { token in
        ExternalServerLauncher.shared.cancelWaiter(token)
    }
    /// 可注入（供單元測試提供外部伺服器位址）
    var externalBaseURLProvider: () -> URL? = { ExternalModelServer.shared.validatedBaseURL }
    /// 可注入（供單元測試不開真實網路直接餵 SSE 事件）
    var sseFactory: ((URLRequest, Bool, @escaping ([String: Any]) -> Void, @escaping (String?) -> Void) -> SSE?)?
    /// 可注入（供單元測試指定假使用者層 settings.json，不讀真實 ~/.claude/settings.json）
    var toolGateUserSettingsPath: String?
    /// 可注入（預設 true；是否合併專案層 <cwd>/.claude/settings*.json 的 permissions.deny）
    var toolGateIncludeProjectSettings: Bool = true
    /// 可注入（供單元測試覆寫 hook 環境變數）
    var toolGateEnvironmentProvider: (() -> [String: String])?
    /// 可注入（供單元測試縮短 SIGTERM→SIGKILL 寬限時間）
    var toolGateKillGraceForTest: TimeInterval?
    /// 可注入（供單元測試強制走非同步背景閘門路徑）
    var forceAsyncToolGateForTest: Bool = false
    var storedMessagesForTest: [[String: Any]] { messages }
    var alwaysAllowedToolsForTest: Set<String> { always }
    private func nameLine() -> String {
        guard let n = chatName?()?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty else { return "" }
        return "\n這段對話的聊天室名稱目前是「\(n)」（使用者在側欄看到的名字）。被問到聊天室名稱就直接回這個，不要依對話內容編。"
    }

    private var messages: [[String: Any]] = []          // 送給模型的整段對話（OpenAI 格式，不含系統提示）
    /// 只撤回還在排隊的訊息。出列後由引擎接手。
    func removeQueuedMessage(id: String) -> Bool {
        let id = id.lowercased()
        guard let index = queue.firstIndex(where: { $0.uuid == id }) else { return false }
        queue.remove(at: index)
        steeringIDs.removeAll { $0 == id }
        return true
    }

    #if DEBUG
    private var sendForTest: ((String) -> Void)?
    var queuedMessageIDsForTest: [String] { queue.map(\.uuid) }

    func beginBusyTurnForTest(_ send: @escaping (String) -> Void) {
        busy = true
        sendForTest = send
    }

    func finishBusyTurnForTest() {
        busy = false
        next()
    }
    #endif

    private var queue: [(uuid: String, text: String, msg: [String: Any])] = []   // msg：輪到它時才記進紀錄（排隊時記會插在上一則回覆前面）
    private var steeringIDs: [String] = []              // ⌃ Enter 訊息在工具批次結束時優先插入
    private var busy = false
    private var turn = 0                                // 每輪加一：停止之後晚到的回呼看這個丟掉
    private var rounds = 0
    private var toolLoop = LocalToolLoop()
    private var toolNotes: [Int: String] = [:]
    private var sse: SSE?
    private var shell: LocalShellRun?
    private var stopping = false                        // 按了停止，指令還沒真的結束：這輪仍算忙
    private var activeGateHandle: LocalToolGate.CancellationHandle?
    private var calls: [(id: String, name: String, args: String)] = []   // 這次回覆要的工具，一個一個做
    private var approvals: [String: (id: String, name: String, input: [String: Any], initialResolvedPath: String?, identity: FileIdentity?, hooks: [LocalToolGate.HookSpec])] = [:]
    /// 無人看管時，強制詢問的卡最多等多久；到期當成拒絕。人在的時候不設期限
    var unattendedApprovalLimit: TimeInterval = 600
    var approvalPollInterval: TimeInterval = 15
    var isUnattended: () -> Bool = { UnattendedModeController.shared.mode == .unattended }
    private var always: Set<String> = []                // 選了「永遠允許」的工具
    private var open: (id: String, kind: String, text: String)?
    private var openParagraphBuffer = ""
    private var usage: [String: Any]?
    private var started = Date()
    private var lastTokens = 0                          // 上一輪結束時上下文多大（超過門檻就先壓縮，LocalCompact.swift）
    private var originalPromptTokens = 0
    var summarizeForCompact = LocalCompact.summarize
    private var compacting = false
    private var retryAttempts = 0
    private var retryWorkItem: DispatchWorkItem?
    private var retryGeneration = 0
    private var externalWaiterToken: ExternalServerLauncher.WaiterToken?
    private static let truncatedToolError = L("模型輸出被長度上限截斷，為了安全沒有執行這個工具，請重新輸出完整指令")

    /// 外部模型通用思考段解析器：同時支援 delta 的 reasoning_content／reasoning 與 content 開頭的 `<think>…</think>`（含跨 chunk 切斷）。
    struct ThinkStreamParser {
        private enum State { case leading, inThink, passthrough }
        private static let openTag = "<think>"
        private static let closeTag = "</think>"

        private var state: State = .leading
        private var buffer = ""
        private var trimLeadingNewlinesNext = false

        mutating func feedContent(_ s: String, emit: (_ kind: String, _ text: String) -> Void) {
            guard !s.isEmpty else { return }
            switch state {
            case .leading:
                buffer += s
                let trimmedStart = buffer.drop(while: { $0.isWhitespace || $0.isNewline })
                if trimmedStart.isEmpty { return }
                if trimmedStart.hasPrefix(Self.openTag) {
                    state = .inThink
                    let afterOpen = String(trimmedStart.dropFirst(Self.openTag.count))
                    buffer = ""
                    if !afterOpen.isEmpty {
                        feedInThink(afterOpen, emit: emit)
                    }
                } else if Self.openTag.hasPrefix(String(trimmedStart)) {
                    return
                } else {
                    state = .passthrough
                    let out = buffer
                    buffer = ""
                    emit("text", out)
                }
            case .inThink:
                feedInThink(s, emit: emit)
            case .passthrough:
                if trimLeadingNewlinesNext {
                    let trimmed = String(s.drop(while: \.isNewline))
                    if !trimmed.isEmpty {
                        trimLeadingNewlinesNext = false
                        emit("text", trimmed)
                    }
                } else {
                    emit("text", s)
                }
            }
        }

        private mutating func feedInThink(_ s: String, emit: (_ kind: String, _ text: String) -> Void) {
            buffer += s
            if let range = buffer.range(of: Self.closeTag) {
                let thought = String(buffer[..<range.lowerBound])
                let rest = String(buffer[range.upperBound...])
                buffer = ""
                state = .passthrough
                if !thought.isEmpty {
                    emit("thinking", thought)
                }
                let trimmedRest = String(rest.drop(while: \.isNewline))
                if !trimmedRest.isEmpty {
                    trimLeadingNewlinesNext = false
                    emit("text", trimmedRest)
                } else {
                    trimLeadingNewlinesNext = true
                }
            } else {
                let keep = Self.closeTag.count - 1
                if buffer.count > keep {
                    let flushCount = buffer.count - keep
                    let idx = buffer.index(buffer.startIndex, offsetBy: flushCount)
                    let flush = String(buffer[..<idx])
                    buffer = String(buffer[idx...])
                    emit("thinking", flush)
                }
            }
        }

        mutating func finish(emit: (_ kind: String, _ text: String) -> Void) {
            guard !buffer.isEmpty else { return }
            let remaining = buffer
            buffer = ""
            switch state {
            case .leading, .passthrough:
                emit("text", remaining)
            case .inThink:
                emit("thinking", remaining)
            }
        }
    }

    /// 外部模型思考段重複偵測：每累積 checkInterval 字檢查一次，在尾端 maxTailLength 字內找最後 windowLength 字的不重疊出現次數。
    struct ThinkRepetitionGuard {
        static let checkInterval = 100
        static let maxTailLength = 6000
        static let windowLength = 80
        static let minUniqueCharacters = 20
        static let repeatThreshold = 3
        static let fencedRepeatThreshold = 6
        /// 短週期循環：4～20 字的片段連續重複這麼多次就中止（不受 minUniqueCharacters 排除；程式碼圍欄內放寬）
        static let shortPeriodRange = 4...20
        static let shortPeriodRepeats = 8
        static let fencedShortPeriodRepeats = 30

        private var tail = ""
        private var tailCount = 0
        private var sinceLastCheck = 0
        private var inCodeFence = false
        private var trailingBackticks = 0
        private var atLineStart = true
        private(set) var triggered = false

        @discardableResult
        mutating func feed(_ piece: String) -> Bool {
            if triggered { return true }
            guard !piece.isEmpty else { return false }

            updateCodeFenceState(with: piece)
            tail += piece
            tailCount += piece.count
            if tailCount > Self.maxTailLength {
                tail.removeFirst(tailCount - Self.maxTailLength)
                tailCount = Self.maxTailLength
            }

            sinceLastCheck += piece.count
            guard sinceLastCheck >= Self.checkInterval else { return false }
            sinceLastCheck %= Self.checkInterval

            // 程式碼圍欄內本來就可能有重複行：門檻拉高到 6 次（仍擋得住真正的無限迴圈）
            if isRepeating(threshold: inCodeFence ? Self.fencedRepeatThreshold : Self.repeatThreshold)
                || isShortPeriodLoop(repeats: inCodeFence ? Self.fencedShortPeriodRepeats : Self.shortPeriodRepeats) {
                triggered = true
                return true
            }
            return false
        }

        /// 尾端是不是「同一個 4～20 字片段連續重複 repeats 次」（例如「後告訴我後確認後繼續」一直接下去）。
        /// 片段本身至少要有 3 種不同的字，且最小週期不得小於 4（單一字元的長條，如 ------、====、空白，不算循環）。
        private func isShortPeriodLoop(repeats: Int) -> Bool {
            let chars = Array(tail.suffix(Self.shortPeriodRange.upperBound * repeats))
            for period in Self.shortPeriodRange {
                let need = period * repeats
                guard chars.count >= need else { break }
                let region = chars[(chars.count - need)...]
                let unit = Array(region.suffix(period))
                // 片段要有至少 3 種不同的「字母／漢字」：純標點、數字、空白的重複（0.0, 0.0, … 或表格 | --- | --- |）是正常內容
                guard Set(unit.filter { $0.isLetter }).count >= 3 else { continue }
                var matches = true
                var i = region.startIndex
                while i < region.endIndex {
                    if chars[i] != unit[(i - region.startIndex) % period] { matches = false; break }
                    i += 1
                }
                guard matches else { continue }
                // 最小週期 < 4（例如 abababab…）的長串不算：以 1～3 的週期檢查整段
                var smallPeriod = false
                for q in 1..<4 where region.count > q {
                    var allSame = true
                    var j = region.startIndex + q
                    while j < region.endIndex {
                        if chars[j] != chars[j - q] { allSame = false; break }
                        j += 1
                    }
                    if allSame { smallPeriod = true; break }
                }
                if !smallPeriod { return true }
            }
            return false
        }

        /// 只有「行首（允許前面有空白）」的連續三個反引號才算圍欄開關；行中提到 ``` 的說明文字不算，
        /// 避免一個孤立的 ``` 讓圍欄狀態卡在 true 而讓偵測永遠失效。
        private mutating func updateCodeFenceState(with piece: String) {
            for ch in piece {
                if ch.isLineBreak {
                    atLineStart = true
                    trailingBackticks = 0
                } else if ch == "`" {
                    if atLineStart || trailingBackticks > 0 {
                        trailingBackticks += 1
                        if trailingBackticks == 3 {
                            inCodeFence.toggle()
                            atLineStart = false
                        }
                    }
                } else if ch == " " || ch == "\t" {
                    if trailingBackticks == 0 { /* 行首縮排，維持 atLineStart */ } else { trailingBackticks = 0; atLineStart = false }
                } else {
                    trailingBackticks = 0
                    atLineStart = false
                }
            }
        }

        private func isRepeating(threshold: Int) -> Bool {
            guard tailCount >= Self.windowLength * threshold else { return false }
            let window = String(tail.suffix(Self.windowLength))
            guard Set(window).count >= Self.minUniqueCharacters else { return false }

            var count = 0
            var searchStart = tail.startIndex
            while let range = tail.range(of: window, options: .literal, range: searchStart..<tail.endIndex) {
                count += 1
                if count >= threshold { return true }
                searchStart = range.upperBound
            }
            return false
        }
    }

    /// 外部 Qwen 模型官方建議取樣參數（內建 mlx 模型不套用）。
    static func externalSamplingParams(thinking: Bool) -> [String: Any] {
        if thinking {
            return [
                "temperature": 0.6,
                "top_p": 0.95,
                "top_k": 20,
                "presence_penalty": 1.5,
                "frequency_penalty": 0.1,   // 次數越多扣越重，從模型端壓住無限循環（presence 只扣一次）；0.1 實測不影響重複性的程式碼
            ]
        } else {
            return [
                "temperature": 0.7,
                "top_p": 0.8,
                "top_k": 20,
                "presence_penalty": 1.5,
                "frequency_penalty": 0.1,   // 次數越多扣越重，從模型端壓住無限循環（presence 只扣一次）；0.1 實測不影響重複性的程式碼
            ]
        }
    }

    /// 外部 Qwen 繁體偏好的 logit_bias（toolchain/qwenlocal/gen-zhtw-bias.py 產生：繁體 token 加分、簡體 token 扣分，key 是 token id 字串）。
    /// 檔案不存在或壞掉就回 nil（不附 logit_bias，照原樣送）；依檔案修改時間快取，不每次重讀 400KB。
    static let zhtwLogitBiasDefaultPath = NSHomeDirectory() + "/.local/share/qwenlocal/zhtw-logit-bias.json"
    private static let zhtwBiasLock = NSLock()
    private static var zhtwBiasCache: (path: String, mtime: Date, value: [String: Double])?
    /// 測試掛鉤（僅帶 --state-dir 的實例與單元測試）：改用指定路徑，避免單元測試讀到使用者真的那份。
    static var testLogitBiasPath: String? = {
        let a = CommandLine.arguments
        guard a.contains("--state-dir"), let i = a.firstIndex(of: "--zhtw-bias-file"), i + 1 < a.count else { return nil }
        return a[i + 1]
    }()
    static func externalLogitBias(
        path: String? = nil,
        defaultPath: String = zhtwLogitBiasDefaultPath,
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isTestProcess: Bool = NSClassFromString("XCTestCase") != nil
    ) -> [String: Double]? {
        if path == nil {
            if arguments.contains("--state-dir") { return nil }
            if (environment["XCTestConfigurationFilePath"] != nil || isTestProcess), testLogitBiasPath == nil {
                return nil
            }
        }
        let p = path ?? defaultPath
        guard let mtime = (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date else { return nil }
        zhtwBiasLock.lock()
        defer { zhtwBiasLock.unlock() }
        if let c = zhtwBiasCache, c.path == p, c.mtime == mtime { return c.value.isEmpty ? nil : c.value }
        var result: [String: Double] = [:]
        if let data = FileManager.default.contents(atPath: p),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for (k, v) in obj {
                guard Int(k) != nil, let n = (v as? NSNumber)?.doubleValue, n.isFinite, abs(n) <= 100 else { continue }
                result[k] = n
            }
        }
        zhtwBiasCache = (p, mtime, result)
        return result.isEmpty ? nil : result
    }

    static func shouldRejectToolBatch(finishReason: String?, toolCount: Int) -> Bool {
        guard toolCount > 0, let reason = finishReason?.lowercased() else { return false }
        return ["length", "max_tokens", "max_output_tokens", "max_tokens_reached", "token_limit"].contains(reason)
    }

    init(session: UUID, directory: String, model: String, transcriptURL: URL? = nil) {
        self.session = session
        self.directory = directory
        self.model = model
        self.transcriptURL = transcriptURL ?? Self.transcript(for: session)
        messages = Self.rebuild(self.transcriptURL, vision: Self.info(model).vision)
    }

    // MARK: 送進去

    func start() {
        emit?(["type": "system", "subtype": "init", "model": "local-" + Self.name(model).lowercased().replacingOccurrences(of: " ", with: "-"),
               "cwd": directory, "session_id": session.uuidString.lowercased()])
    }

    /// 工作台要寫給 claude 的東西 → 使用者訊息排隊、權限回覆接著做
    func outgoing(_ obj: [String: Any]) {
        switch obj["type"] as? String {
        case "user":
            guard let msg = obj["message"] as? [String: Any] else { return }
            // 內部送的 /effort 之類（沒有 uuid）是給 Claude 的；使用者打的 / 開頭路徑有 uuid，要照送，吃掉了狀態會一直是工作中
            if obj["uuid"] == nil, let s = msg["content"] as? String, s.hasPrefix("/") { return }
            let uuid = (obj["uuid"] as? String)?.lowercased() ?? UUID().uuidString.lowercased()
            queue.append((uuid, Self.text(msg), msg))
            next()
        case "control_response":
            guard let r = obj["response"] as? [String: Any], let rid = r["request_id"] as? String,
                  let a = approvals.removeValue(forKey: rid) else { return }
            let ans = r["response"] as? [String: Any] ?? [:]
            if ans["behavior"] as? String == "allow" {
                // 等待確認期間可能已切換到 plan 模式：核准時立即重檢，plan 不得寫或跑指令
                if a.name != "Read", mode == "plan" {
                    finishTool(a.id, "規劃模式不能改東西", error: true, toModel: "Plan mode: you may only read files. Describe the plan instead.")
                    return
                }
                if ans["updatedPermissions"] != nil { always.insert(a.name) }
                recheckGateAndRunApproved(a)
            } else {
                denied(a.id)
            }
        default:
            break
        }
    }

    /// 停止這一輪（Esc）：斷掉串流、殺掉正在跑的指令，還在等的權限卡收掉
    func interrupt() {
        guard busy, !compacting, !stopping else { return }   // 壓縮中按停止：等 Claude 整理完（最多幾分鐘），不中斷
        cancelRetry()
        retryAttempts = 0
        if let token = externalWaiterToken {
            externalWaiterToken = nil
            cancelExternalServerWaiter(token)
        }
        turn += 1
        activeGateHandle?.cancel()
        activeGateHandle = nil
        sse?.cancel(); sse = nil
        for rid in approvals.keys { emit?(["type": "control_cancel_request", "request_id": rid]) }
        approvals.removeAll()
        guard let run = shell else { return finishInterrupt() }
        // 有指令在跑：等它（連同子程序）真的結束才說「已停止」。主執行緒不等
        shell = nil
        run.requestStop()       // 旗標先在這裡設好：啟動的工作可能已經排在背景，不能搶在停止前面跑起來
        stopping = true
        let t = turn
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let gone = run.stop()
            DispatchQueue.main.async {
                guard let self, self.stopping, self.turn == t else { return }     // 等的時候格子關掉了
                self.stopping = false
                self.finishInterrupt(leftRunning: !gone)
            }
        }
    }

    /// 停好之後收尾：補齊對話格式、告訴畫面停了
    private func finishInterrupt(leftRunning: Bool = false) {
        if leftRunning, let c = calls.first(where: { $0.name == "Bash" }) {
            let res: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": c.id, "is_error": true,
                "content": L("按了停止，但這個指令有程序停不掉，可能還在背景跑。")]]]]
            emit?(res); record(res)
        }
        let partial = open?.kind == "text" ? (open?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : ""
        closeOpen()
        // 模型要了工具但還沒做完的：補上結果，不然下一輪的對話格式不對
        for c in calls { messages.append(["role": "tool", "tool_call_id": c.id, "content": "Interrupted by the user."]) }
        calls.removeAll()
        // 對話要 user／assistant 交替（很多本機模型的範本不接受連續兩個 user）：中斷的這輪補一則 assistant 收尾，已經串流出來的字也帶進去
        messages.append(["role": "assistant", "content": (partial.isEmpty ? "" : partial + "\n\n") + "[Request interrupted by user]"])
        emit?(["type": "user", "message": ["role": "user", "content": "[Request interrupted by user]"]])
        emit?(["type": "result", "subtype": "error_during_execution", "is_error": true, "duration_ms": ms()])
        done()
    }

    /// ⌃ Enter：工具批次結束後、下次叫模型前插入；不打斷目前的模型或工具工作
    func steer(_ uuid: String) {
        let id = uuid.lowercased()
        guard let i = queue.firstIndex(where: { $0.uuid == id }), !steeringIDs.contains(id) else { return }
        let message = queue.remove(at: i)
        let insertAt = queue.prefix { steeringIDs.contains($0.uuid) }.count
        queue.insert(message, at: insertAt)
        steeringIDs.append(id)
    }

    /// 格子關掉：停下來，不再送事件
    func close() {
        if let token = externalWaiterToken {
            externalWaiterToken = nil
            cancelExternalServerWaiter(token)
        }
        activeGateHandle?.cancel()
        activeGateHandle = nil
        if busy { turn += 1; sse?.cancel(); stopShellInBackground(); if !compacting, !isExternal { LocalServer.shared.end() } }      // 壓縮中已經交還過使用名額（done 先 end 才進 compact），再扣一次會把別的聊天室的模型關掉
        approvals.removeAll()
        queue.removeAll()
        steeringIDs.removeAll()
        cancelRetry()
        stopping = false
        emit = nil
    }

    private func stopShellInBackground() {
        guard let run = shell else { return }
        shell = nil
        run.requestStop()
        DispatchQueue.global(qos: .userInitiated).async { run.stop() }
    }

    private func next() {
        guard !busy, !queue.isEmpty else { return }
        retryAttempts = 0
        let q = queue.removeFirst()
        #if DEBUG
        if let sendForTest { sendForTest(q.uuid); return }
        #endif
        steeringIDs.removeAll { $0 == q.uuid }
        record(["type": "user", "uuid": q.uuid, "message": q.msg])
        busy = true
        started = Date()
        rounds = 0
        toolLoop = LocalToolLoop()
        if !isExternal { LocalServer.shared.begin() }
        emit?(["type": "user", "isReplay": true, "uuid": q.uuid, "message": ["role": "user", "content": []]])
        messages.append(["role": "user", "content": Self.content(q.msg, vision: Self.info(model).vision)])
        ask()
    }

    private func done() {
        busy = false
        cancelRetry()
        if !isExternal { LocalServer.shared.end() }
        if lastTokens >= LocalCompact.threshold(model: model), messages.count > 2 { compact() } else { next() }
    }

    /// When a complete tool batch has returned, deliver the earliest ⌃ Enter message before the next model request.
    @discardableResult
    private func consumeSteeredMessage() -> Bool {
        while let id = steeringIDs.first {
            steeringIDs.removeFirst()
            guard let index = queue.firstIndex(where: { $0.uuid == id }) else { continue }
            let q = queue.remove(at: index)
            record(["type": "user", "uuid": q.uuid, "message": q.msg])
            emit?(["type": "user", "isReplay": true, "uuid": q.uuid, "message": ["role": "user", "content": []]])
            toolLoop = LocalToolLoop()
            messages.append(["role": "user", "content": Self.content(q.msg, vision: Self.info(model).vision)])
            return true
        }
        return false
    }

    private func cancelRetry() {
        retryGeneration += 1
        retryWorkItem?.cancel()
        retryWorkItem = nil
    }

    private func retry(_ error: String) -> Bool {
        guard let plan = RetryPolicy.plan(error: error, completedRetries: retryAttempts) else { return false }
        retryAttempts = plan.attempt
        closeOpen()
        emit?(RetryPolicy.event(attempt: plan.attempt, delay: plan.delay))
        cancelRetry()
        let generation = retryGeneration
        let expectedTurn = turn
        retryWorkItem = RetryPolicy.schedule(after: plan.delay) { [weak self] in
            guard let self, self.retryGeneration == generation, self.turn == expectedTurn, self.busy else { return }
            self.retryWorkItem = nil
            self.ask()
        }
        return true
    }

    /// 上下文太長：先請 Claude 把前面整理成摘要，再送下一則（排隊中的訊息等它做完）。失敗就照原樣繼續
    private func compact() {
        compacting = true
        busy = true
        let pre = lastTokens
        let t = turn
        emit?(["type": "system", "subtype": "status", "status": "compacting"])
        summarizeForCompact(messages, Self.name(model)) { [weak self] summary, err in
            guard let self else { return }
            self.compacting = false
            self.busy = false
            guard self.turn == t else { return }      // 壓縮的時候這格被關了（close 會把 turn 加一）：不要再接著做佇列裡的訊息和工具
            if let summary {
                let note = LocalCompact.summaryMessage(summary)
                self.toolNotes.removeAll()
                self.messages = [["role": "user", "content": note], ["role": "assistant", "content": LocalCompact.ack]]
                let meta: [String: Any] = ["trigger": "auto", "pre_tokens": pre, "post_tokens": LocalCompact.estimateTokens(note), "summarized_by": "claude-" + (LocalCompact.claudeModel(Prefs.shared.localCompactModel) ?? "haiku")]
                self.record(["type": "system", "subtype": "compact_boundary", "compact_metadata": meta])
                self.record(["type": "user", "isCompactSummary": true, "message": ["role": "user", "content": note]])
                self.emit?(["type": "system", "subtype": "status", "status": NSNull()])
                self.emit?(["type": "system", "subtype": "compact_boundary", "compact_metadata": meta])
                self.lastTokens = 0
            } else {
                // 這次不壓（下一輪還超過會再試）；照原樣送，紀錄不動
                self.emit?(["type": "system", "subtype": "status", "status": "compact_failed", "message": L("自動壓縮沒成功，照原樣繼續：") + (err ?? "")])
                self.lastTokens = 0
            }
            self.next()
        }
    }

    private func fail(_ msg: String) {
        retryAttempts = 0
        let partial = open?.kind == "text" ? (open?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : ""
        closeOpen()
        // 跟 interrupt 一樣：補工具結果、補一則 assistant 收尾，不然下一則會是連續兩個 user（Gemma 等範本會一直報錯）
        if busy {
            for c in calls { messages.append(["role": "tool", "tool_call_id": c.id, "content": "Failed."]) }
            calls.removeAll()
            if messages.last?["role"] as? String != "assistant" {
                messages.append(["role": "assistant", "content": (partial.isEmpty ? "" : partial + "\n\n") + "[Request failed]"])
            }
        }
        emit?(["type": "result", "subtype": "error_during_execution", "is_error": true, "result": msg, "duration_ms": ms()])
        done()
    }

    private func ms() -> Int { Int(Date().timeIntervalSince(started) * 1000) }

    /// 問模型一次（一輪裡可能好幾次：每做完一批工具就再問）
    private func ask() {
        rounds += 1
        guard rounds <= 40 else { fail(L("本機模型這一輪叫了太多次工具，先停在這裡")); return }
        if isExternal {
            let t = turn
            var finished = false
            var assignedToken: ExternalServerLauncher.WaiterToken?
            let token = ensureExternalServer({ [weak self] in
                guard let self, self.turn == t else { return }
                self.emit?(["type": "system", "subtype": "status", "status": "external_starting", "message": L("Qwen 啟動中…")])
            }, { [weak self] err in
                finished = true
                guard let self else { return }
                if let tok = assignedToken, self.externalWaiterToken == tok {
                    self.externalWaiterToken = nil
                }
                guard self.turn == t else { return }
                if let err {
                    self.fail(L("Qwen 啟動失敗：\(err)。訊息已在紀錄裡，請稍後再送一次"))
                    return
                }
                self.request()
            })
            assignedToken = token
            if !finished, self.turn == t, self.busy {
                externalWaiterToken = token
            }
            return
        }
        let t = turn
        ensureLocalServer(model) { [weak self] err in
            guard let self, self.turn == t else { return }
            if let err { self.fail(err); return }
            self.request()
        }
    }

    private func request() {
        let m = Self.info(model)
        let external = isExternal
        let endpointURL: URL
        if external {
            guard let extBase = externalBaseURLProvider() else {
                fail(L("外部伺服器位址不合規定（只允許本機 http://127.0.0.1、localhost 或 ::1）"))
                return
            }
            endpointURL = extBase.appendingPathComponent("chat").appendingPathComponent("completions")
        } else {
            endpointURL = URL(string: LocalServer.shared.base + "/v1/chat/completions")!
        }
        // 這個模型認得的強度（從別的模型帶來的 xhigh 之類就用它的預設）
        let level = effort.flatMap { Self.levels(model).contains($0) ? $0 : nil } ?? Self.defaultLevel(model)
        let wireModel = external
            ? ExternalModelServer.rawModelID(from: model)
            : (m.engine == .omlx ? LocalModelDiscovery.modelIDForOmlx(model) : model)
        let system = ["role": "system", "content": systemPrompt()]
        var body: [String: Any] = [
            "model": wireModel,
            "stream": true, "stream_options": ["include_usage": true], "max_tokens": max(8192, m.maxTokens ?? 8192),
            "temperature": m.temperature,
            "messages": [system],
        ]
        switch m.think {
        case .lfm:
            body["top_k"] = 50; body["repetition_penalty"] = 1.05   // LFM2.5 建議的取樣
            body["chat_template_kwargs"] = ["enable_thinking": level == "high"]   // 範本加的開關（template）
        case .qwen:
            body["chat_template_kwargs"] = ["enable_thinking": level == "high"]
            // mlx_vlm 的伺服器不看 chat_template_kwargs，要寫在最外層，避免模型忽略關閉思考的設定。
            if m.vision { body["enable_thinking"] = level == "high" }
            if external {
                for (key, value) in Self.externalSamplingParams(thinking: level == "high") {
                    body[key] = value
                }
                if ExternalModelServer.rawModelID(from: model).lowercased().hasPrefix("qwen4"),
                   let bias = Self.externalLogitBias(path: Self.testLogitBiasPath) {
                    body["logit_bias"] = bias
                }
            }
        case .harmony: body["chat_template_kwargs"] = ["reasoning_effort": level ?? "low"]
        default: break
        }
        if m.tools { body["tools"] = Self.toolSpecs(plan: mode == "plan", external: external) }
        originalPromptTokens = 0
        var history = messages
        if m.tools {
            let window = LocalCompact.contextWindow(model) ?? 32_768
            // 只有提示與工具規格進入上下文，logit_bias 等取樣選項不計入。
            let specs = body["tools"] as? [[String: Any]] ?? []
            let overhead = LocalToolContext.cost([system] + specs)
            let maxOutput = max(8192, m.maxTokens ?? 8192)
            let reserve = min(maxOutput, window / 3)
            let budget = window - reserve - overhead - 64
            let originalCost = LocalToolContext.cost(messages)
            guard budget > 0, let fitted = LocalToolContext.fit(messages, budget: budget, notes: toolNotes, originalCost: originalCost) else {
                fail(L("本機模型的上下文放不下目前需求與最近的工具結果，已停止這一輪。"))
                return
            }
            history = fitted
            originalPromptTokens = overhead + originalCost
            if reserve < maxOutput {
                let used = LocalToolContext.cost(history)
                body["max_tokens"] = min(maxOutput, window - overhead - 64 - used)
            }
        }
        body["messages"] = [system] + history
        var r = URLRequest(url: endpointURL)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        // 外部串流改以 180 秒當無資料閒置時限（總時限由 makeStreamingURLSessionConfiguration 放寬至 24 小時）；內建維持 600 秒（首次讀模型進記憶體）
        r.timeoutInterval = external ? 300 : 600   // 外部：閒置 300 秒（長上下文 prefill 期間不會有任何資料）
        usage = nil
        var pending: [Int: (id: String, name: String, args: String)] = [:]
        var finishReason: String?
        // LFM 關掉思考時還是常常先講一小段、吐一個 </think> 才正式回答（實測）：開頭先壓著，
        // 看到 </think> 就把前面那段當思考；壓了 200 字還沒看到、或講完了，就當一般回答放出來。其他模型不用壓
        var held = "", decided = m.think != .lfm || level == "high"
        // LFM 放行之後還是可能吐 </think>，而且會被切在兩段之間（"</thi" + "nk>"）：結尾可能是半個標記的先留著，跟下一段接起來再刪
        var carry = ""
        let tag = "</think>"
        let t = turn
        var externalThinkParser = ThinkStreamParser()
        var repetitionGuard = ThinkRepetitionGuard()
        var textRepetitionGuard = ThinkRepetitionGuard()
        func abortOnRepetition() {
            self.turn += 1
            self.sse?.cancel()
            self.sse = nil
            self.fail(L("Qwen 陷入重複，已停止；可以換個說法再問一次"))
        }
        func feedText(_ text: String) {
            self.chunk("text", text)
            if external, textRepetitionGuard.feed(text) {
                abortOnRepetition()
            }
        }
        func feedThinking(_ text: String) {
            self.chunk("thinking", text)
            if external, repetitionGuard.feed(text) {
                abortOnRepetition()
            }
        }
        func flushCarry() { if !carry.isEmpty { chunk("text", carry); carry = "" } }
        func release() {
            guard !decided else { return }
            decided = true
            chunk("text", held.trimmingCharacters(in: .newlines))
        }
        func content(_ s: String) {
            if external {
                externalThinkParser.feedContent(s) { kind, text in
                    guard self.turn == t else { return }
                    if kind == "thinking" {
                        feedThinking(text)
                    } else if kind == "text" {
                        feedText(text)
                    } else {
                        self.chunk(kind, text)
                    }
                }
                return
            }
            if decided {
                guard m.think == .lfm else { chunk("text", s); return }
                let t = (carry + s).replacingOccurrences(of: tag, with: "")
                let k = (1..<tag.count).reversed().first { t.hasSuffix(String(tag.prefix($0))) } ?? 0
                carry = String(t.suffix(k))
                chunk("text", String(t.dropLast(k)))
                return
            }
            held += s
            if let r = held.range(of: "</think>") {
                decided = true
                chunk("thinking", String(held[..<r.lowerBound]))
                closeOpen()
                chunk("text", String(held[r.upperBound...]).trimmingCharacters(in: .newlines))
            } else if held.count > 200 { release() }
        }
        let onEvent: ([String: Any]) -> Void = { [weak self] o in
            guard let self, self.turn == t else { return }
            if let u = o["usage"] as? [String: Any] { self.usage = u }
            for c in o["choices"] as? [[String: Any]] ?? [] {
                guard self.turn == t else { return }
                if let reason = c["finish_reason"] as? String { finishReason = reason }
                let d = c["delta"] as? [String: Any] ?? [:]
                let parts = LocalModelDiscovery.streamParts(in: d)
                for reasoning in parts.reasoning {
                    guard self.turn == t else { return }
                    feedThinking(reasoning)
                }
                guard self.turn == t else { return }
                if let answer = parts.content { content(answer) }
                for tc in d["tool_calls"] as? [[String: Any]] ?? [] {
                    release()
                    let i = (tc["index"] as? NSNumber)?.intValue ?? pending.count
                    let f = tc["function"] as? [String: Any] ?? [:]
                    let tcID = (tc["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    var cur = pending[i] ?? (tcID ?? "call_" + UUID().uuidString.prefix(8).lowercased(), "", "")
                    if let n = f["name"] as? String { cur.name += n }
                    if let a = f["arguments"] as? String { cur.args += a }
                    pending[i] = cur
                }
            }
        }
        let onDone: (String?) -> Void = { [weak self] err in
            guard let self, self.turn == t else { return }
            self.sse = nil
            if let err {
                if self.retry(err) { return }
                self.fail(L("本機模型：") + err)
                return
            }
            self.retryAttempts = 0
            if external {
                externalThinkParser.finish { kind, text in
                    guard self.turn == t else { return }
                    if kind == "thinking" {
                        feedThinking(text)
                    } else {
                        self.chunk(kind, text)
                    }
                }
                guard self.turn == t else { return }
            } else {
                release()
                flushCarry()
            }
            let tools = pending.keys.sorted().compactMap { pending[$0] }
            // 想到結束都沒吐 </think>（伺服器整段都當思考送）：沒有正式回答也沒叫工具，不要當成功
            let answered = self.open?.kind == "text" && !(self.open?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if !external, m.think == .lfm, level == "high", tools.isEmpty, !answered {
                self.fail(L("本機模型想完之前就結束了，沒有正式回答，請重試"))
                return
            }
            self.replied(tools, finishReason: finishReason)
        }
        if let factory = sseFactory {
            let created = factory(r, external, onEvent, onDone)
            if turn == t {
                sse = created
            } else {
                created?.cancel()
            }
        } else {
            sse = SSE(r, noProxyAndNoRedirect: external, onEvent: onEvent, onDone: onDone)
        }
    }

    /// 模型這次講完了：有要工具就一個一個做，做完再問；沒有就是這一輪結束
    private func replied(_ tools: [(id: String, name: String, args: String)], finishReason: String? = nil, continueAfterTruncation: Bool = true) {
        let text = open?.kind == "text" ? open!.text : ""
        closeOpen()
        let rejected = Self.shouldRejectToolBatch(finishReason: finishReason, toolCount: tools.count)
        if !rejected, toolLoop.repeatedOpening(text, tools: tools) {
            fail(L("本機模型重複相同的開場白，已停止這一輪。"))
            return
        }
        var a: [String: Any] = ["role": "assistant", "content": text.trimmingCharacters(in: .whitespacesAndNewlines)]
        if !tools.isEmpty {
            a["tool_calls"] = tools.map { ["id": $0.id, "type": "function", "function": ["name": $0.name, "arguments": $0.args.isEmpty ? "{}" : $0.args]] }
        }
        messages.append(a)
        if rejected {
            failTruncatedToolBatch(tools)
            if continueAfterTruncation { ask() }
            return
        }
        guard !tools.isEmpty else {
            var out: [String: Any] = ["type": "result", "subtype": "success", "is_error": false, "duration_ms": ms()]
            if let u = usage { out["usage"] = ["input_tokens": u["prompt_tokens"] ?? 0, "output_tokens": u["completion_tokens"] ?? 0] }
            let prompt = (usage?["prompt_tokens"] as? NSNumber)?.intValue ?? 0
            let completion = (usage?["completion_tokens"] as? NSNumber)?.intValue ?? LocalCompact.estimateTokens(text)
            lastTokens = max(originalPromptTokens, prompt) + completion
            emit?(out)
            done()
            return
        }
        calls = tools
        nextTool()
    }

    private func failTruncatedToolBatch(_ tools: [(id: String, name: String, args: String)]) {
        calls.removeAll()
        for c in tools {
            let input = (try? JSONSerialization.jsonObject(with: Data(c.args.utf8))) as? [String: Any] ?? [:]
            let use = toolUse(c.id, c.name, input)
            emit?(use); record(use)
            let result: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": c.id, "content": Self.truncatedToolError, "is_error": true]]]]
            emit?(result); record(result)
            messages.append(["role": "tool", "tool_call_id": c.id, "content": Self.truncatedToolError])
        }
        emit?(["type": "system", "subtype": "status", "status": "tool_calls_truncated", "message": Self.truncatedToolError])
    }

    private func nextTool() {
        guard let c = calls.first else {
            if consumeSteeredMessage() { ask(); return }
            ask()
            return
        }
        if toolLoop.repeatedCall(c.name, args: c.args) {
            fail(L("本機模型重複呼叫相同參數的工具，已停止這一輪。") + "（\(c.name)）")
            return
        }
        let input = (try? JSONSerialization.jsonObject(with: Data(c.args.utf8))) as? [String: Any] ?? [:]
        let use = toolUse(c.id, c.name, input)
        emit?(use); record(use)
        guard Self.toolNames.contains(c.name) else {
            finishTool(c.id, "沒有這個工具：\(c.name)", error: true, toModel: "Unknown tool \(c.name). Available tools: \(Self.toolNames.joined(separator: ", ")).")
            return
        }
        if c.name != "Read", mode == "plan" {
            finishTool(c.id, "規劃模式不能改東西", error: true, toModel: "Plan mode: you may only read files. Describe the plan instead.")
            return
        }
        let dir = directory
        let currentMode = mode
        let sessionID = session.uuidString.lowercased()
        let transcriptPath = transcriptURL.path
        let userSettingsPath = LocalToolGate.resolveUserSettingsPath(overridePath: toolGateUserSettingsPath)
        let includeProject = toolGateIncludeProjectSettings
        let envProvider = toolGateEnvironmentProvider
        let killGrace = toolGateKillGraceForTest

        // 僅在單元測試行程、未指定假使用者設定檔且 <cwd>/.claude 明確 ENOENT 時走同步快路徑（相容既有同步斷言單測）；
        // 正式行程與任何存在設定檔的情境一律在背景佇列讀設定、跑 realpath 與 PreToolUse hooks，不阻塞主執行緒。
        let canFastPathInUnitTest: Bool = {
            guard !forceAsyncToolGateForTest,
                  LocalToolGate.isXCTestProcess(),
                  userSettingsPath == nil else { return false }
            if !includeProject { return true }
            return LocalToolGate.isDotClaudeDefinitelyAbsent(in: dir)
        }()
        let isFileTool = c.name == "Read" || c.name == "Write" || c.name == "Edit"
        if canFastPathInUnitTest {
            let hasFilePath = isFileTool && (input["file_path"] as? String).map { !$0.isEmpty } == true
            let expanded = hasFilePath ? Self.path(input, dir) : nil
            let originalLexical = expanded.map { LocalToolGate.lexicalStandardizedPath($0) }
            let resolvedFilePath = expanded.map { Self.kernelResolvedPath($0) }
            let readInside = c.name == "Read" && resolvedFilePath.map { Self.isInsideResolved($0, root: dir) } == true
            let writeInsidePath = (c.name == "Write" || c.name == "Edit")
                && originalLexical != nil && resolvedFilePath != nil
                && Self.isWriteInsideResolved(lexical: originalLexical!, resolved: resolvedFilePath!, root: dir)
            applyGateDecision(.allow, toolID: c.id, toolName: c.name, input: input, resolvedFilePath: resolvedFilePath, identity: resolvedFilePath.map(FileIdentity.capture), hooks: [], readInside: readInside, writeInsidePath: writeInsidePath)
            return
        }

        // 檢查點在權限確認卡之前（被擋的工具不會彈卡、按「永遠允許」也繞不過）；
        // 設定讀取、realpath、PreToolUse hooks 全在背景佇列執行，回主執行緒須驗 turn 與權限模式（00.09.52 v2 #6）。
        let t = turn
        let cancelHandle = LocalToolGate.CancellationHandle()
        activeGateHandle?.cancel()
        activeGateHandle = cancelHandle

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var gateInput = input
            var originalLexical: String?
            var resolvedFilePath: String?
            var extraCandidates: [String] = []
            if isFileTool, let rawPath = input["file_path"] as? String, !rawPath.isEmpty {
                let expanded = Self.path(input, dir)
                let lexical = LocalToolGate.lexicalStandardizedPath(expanded)
                let resolved = Self.kernelResolvedPath(expanded)
                originalLexical = lexical
                resolvedFilePath = resolved
                gateInput["file_path"] = resolved
                extraCandidates = [lexical]
            }
            let identity = resolvedFilePath.map(FileIdentity.capture)
            var hooks: [LocalToolGate.HookSpec] = []
            let decision = LocalToolGate.evaluate(
                toolName: c.name,
                toolInput: gateInput,
                cwd: dir,
                sessionID: sessionID,
                transcriptPath: transcriptPath,
                permissionMode: currentMode,
                userSettingsPath: userSettingsPath,
                includeProjectSettings: includeProject,
                additionalFilePathCandidates: extraCandidates,
                environmentProvider: envProvider,
                killGrace: killGrace,
                cancellation: cancelHandle,
                captureHooks: { hooks = $0 }
            )
            let readInside: Bool
            let writeInsidePath: Bool
            switch decision {
            case .allow, .ask:
                readInside = c.name == "Read" && resolvedFilePath.map { Self.isInsideResolved($0, root: dir) } == true
                writeInsidePath = (c.name == "Write" || c.name == "Edit")
                    && originalLexical != nil && resolvedFilePath != nil
                    && Self.isWriteInsideResolved(lexical: originalLexical!, resolved: resolvedFilePath!, root: dir)
            case .block, .cancelled:
                readInside = false
                writeInsidePath = false
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if self.activeGateHandle === cancelHandle {
                    self.activeGateHandle = nil
                }
                guard self.turn == t else { return }
                self.applyGateDecision(decision, toolID: c.id, toolName: c.name, input: input, resolvedFilePath: resolvedFilePath, identity: identity, hooks: hooks, readInside: readInside, writeInsidePath: writeInsidePath)
            }
        }
    }

    /// 確認卡核准後、真正執行前，在背景重新解析實際路徑並重查 deny 與 hook 設定，避免重複執行 hook（防 symlink 掉包與設定變更），
    /// 回主執行緒再次確認 turn 與 plan 模式後才執行工具。
    private func recheckGateAndRunApproved(_ approved: (id: String, name: String, input: [String: Any], initialResolvedPath: String?, identity: FileIdentity?, hooks: [LocalToolGate.HookSpec])) {
        let dir = directory
        let currentMode = mode
        let sessionID = session.uuidString.lowercased()
        let transcriptPath = transcriptURL.path
        let userSettingsPath = LocalToolGate.resolveUserSettingsPath(overridePath: toolGateUserSettingsPath)
        let includeProject = toolGateIncludeProjectSettings
        let envProvider = toolGateEnvironmentProvider
        let killGrace = toolGateKillGraceForTest
        let isFileTool = approved.name == "Read" || approved.name == "Write" || approved.name == "Edit"

        let t = turn
        let cancelHandle = LocalToolGate.CancellationHandle()
        activeGateHandle?.cancel()
        activeGateHandle = cancelHandle

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var recheckInput = approved.input
            var recheckResolvedPath: String?
            var extraCandidates: [String] = []
            if isFileTool, let rawPath = approved.input["file_path"] as? String, !rawPath.isEmpty {
                let expanded = Self.path(approved.input, dir)
                let lexical = LocalToolGate.lexicalStandardizedPath(expanded)
                let resolved = Self.kernelResolvedPath(expanded)
                recheckResolvedPath = resolved
                recheckInput["file_path"] = resolved
                extraCandidates = [lexical]
            }

            let decision = LocalToolGate.evaluate(
                toolName: approved.name,
                toolInput: recheckInput,
                cwd: dir,
                sessionID: sessionID,
                transcriptPath: transcriptPath,
                permissionMode: currentMode,
                userSettingsPath: userSettingsPath,
                includeProjectSettings: includeProject,
                additionalFilePathCandidates: extraCandidates,
                environmentProvider: envProvider,
                killGrace: killGrace,
                cancellation: cancelHandle,
                approvedHooks: approved.hooks
            )

            DispatchQueue.main.async {
                guard let self else { return }
                if self.activeGateHandle === cancelHandle {
                    self.activeGateHandle = nil
                }
                guard self.turn == t else { return }
                // 重跑 gate 期間若切到 plan，仍須立即擋下非 Read 工具
                if approved.name != "Read", self.mode == "plan" {
                    self.finishTool(approved.id, "規劃模式不能改東西", error: true, toModel: "Plan mode: you may only read files. Describe the plan instead.")
                    return
                }
                switch decision {
                case .cancelled:
                    return
                case .block(let reason, let stopTurn, let logDetail):
                    let message = "被 hook／規則擋下：\(reason)"
                    EventLog.log("本機模型", "工具被擋（\(approved.name)）：\(logDetail)")
                    self.emit?(["type": "system", "subtype": "permission_denied", "tool_use_id": approved.id, "tool_name": approved.name])
                    if stopTurn {
                        self.blockedStopTurn(approved.id, message: message)
                    } else {
                        self.finishTool(approved.id, message, error: true, toModel: message)
                    }
                case .allow, .ask:
                    // 若等待確認期間符號連結被換成另一個實際目標（即使未命中 deny），使用者從未核准新目標，採 fail-closed 擋下
                    if isFileTool,
                       let initialPath = approved.initialResolvedPath,
                       let currentPath = recheckResolvedPath,
                       !Self.sameApprovedPath(initialPath, currentPath) {
                        let reason = "目標檔案實際路徑在等待確認期間已變更（fail-closed）"
                        let message = "被 hook／規則擋下：\(reason)"
                        EventLog.log("本機模型", "工具被擋（\(approved.name)）：\(reason)（原：\(initialPath) → 新：\(currentPath)）")
                        self.emit?(["type": "system", "subtype": "permission_denied", "tool_use_id": approved.id, "tool_name": approved.name])
                        self.finishTool(approved.id, message, error: true, toModel: message)
                        return
                    }
                    self.run(approved.id, approved.name, recheckInput, pinnedResolvedPath: recheckResolvedPath, identity: approved.identity)
                }
            }
        }
    }

    private func applyGateDecision(
        _ decision: LocalToolGate.Decision,
        toolID: String,
        toolName: String,
        input: [String: Any],
        resolvedFilePath: String?,
        identity: FileIdentity?,
        hooks: [LocalToolGate.HookSpec],
        readInside: Bool,
        writeInsidePath: Bool
    ) {
        switch decision {
        case .cancelled:
            return
        case .block(let reason, let stopTurn, let logDetail):
            let message = "被 hook／規則擋下：\(reason)"
            EventLog.log("本機模型", "工具被擋（\(toolName)）：\(logDetail)")
            emit?(["type": "system", "subtype": "permission_denied", "tool_use_id": toolID, "tool_name": toolName])
            if stopTurn {
                blockedStopTurn(toolID, message: message)
            } else {
                finishTool(toolID, message, error: true, toModel: message)
            }
        case .ask(let reason):
            // 等待 gate 期間可能已切到 plan：plan 模式下非 Read 一律擋下，不彈確認卡也不執行
            if toolName != "Read", mode == "plan" {
                finishTool(toolID, "規劃模式不能改東西", error: true, toModel: "Plan mode: you may only read files. Describe the plan instead.")
                return
            }
            // v2 #5：permissionDecision == "ask" → 強制跳確認框（即使 bypassPermissions／永遠允許／auto）
            let rid = "local-\(UUID().uuidString.prefix(8))"
            approvals[rid] = (toolID, toolName, input, resolvedFilePath, identity, hooks)
            var request: [String: Any] = ["subtype": "can_use_tool", "tool_name": toolName, "input": input, "tool_use_id": toolID]
            // 只顯示 codenv 自己寫的理由；hook 給的文字不帶上畫面
            if let reason, reason.hasPrefix(LocalToolGate.bashDoubtPrefix) {
                request["codenv_note"] = String(reason.dropFirst(LocalToolGate.bashDoubtPrefix.count))
            }
            emit?(["type": "control_request", "request_id": rid, "request": request])
            watchForcedApproval(rid, unattendedSince: isUnattended() ? Date() : nil)
        case .allow:
            // 等待 gate 期間可能已切到 plan：即使該工具曾被設為永遠允許，plan 下也不得執行或彈卡
            if toolName != "Read", mode == "plan" {
                finishTool(toolID, "規劃模式不能改東西", error: true, toModel: "Plan mode: you may only read files. Describe the plan instead.")
                return
            }
            let writeInside = mode == "acceptEdits" && writeInsidePath
            // 不用問的：讀檔；接受修改＝讀、寫、改檔；自動（僅內建模型）、全部允許＝都不問；選過「永遠允許」的
            // 讀檔：在這個工作資料夾裡才不問；資料夾外的絕對路徑（模型被誘導去讀私密檔案）要問
            let auto = Self.shouldAutoApproveTool(
                name: toolName,
                mode: mode,
                isExternal: isExternal,
                readInside: readInside,
                writeInside: writeInside,
                alwaysAllowed: always.contains(toolName)
            )
            if auto { run(toolID, toolName, input, pinnedResolvedPath: resolvedFilePath, identity: identity); return }
            let rid = "local-\(UUID().uuidString.prefix(8))"
            approvals[rid] = (toolID, toolName, input, resolvedFilePath, identity, hooks)
            emit?(["type": "control_request", "request_id": rid,
                   "request": ["subtype": "can_use_tool", "tool_name": toolName, "input": input, "tool_use_id": toolID]])
        }
    }

    static func shouldAutoApproveTool(
        name: String,
        mode: String?,
        isExternal: Bool,
        readInside: Bool,
        writeInside: Bool,
        alwaysAllowed: Bool
    ) -> Bool {
        if mode == "plan", name != "Read" { return false }
        if isExternal, name == "Read" {
            // 外部模型在 acceptEdits 與 auto 模式下，工作資料夾外的 Read 仍須確認（僅資料夾內、永遠允許、bypassPermissions 放行）
            return readInside || alwaysAllowed || mode == "bypassPermissions"
        }
        // 使用者要求外部 Qwen 在預設模式下 Write／Edit／Bash 要跳確認（Qwen 比 Claude 弱，mode == "auto" 不算自動放行）
        let autoModeApplies = mode == "auto" && !isExternal
        return readInside || writeInside || alwaysAllowed || autoModeApplies || mode == "bypassPermissions"
            // acceptEdits ＝ 接受「改檔」：不包含讀工作資料夾外的檔（內建與外部模型同規則，00.09.51 起；
            // 資料夾內的 Read 已由 readInside 放行）
            || (mode == "acceptEdits" && name != "Bash" && name != "Read" && (name != "Write" && name != "Edit" || writeInside))
    }

    /// 做工具（在背景做，做完回主執行緒）
    private func run(_ id: String, _ name: String, _ input: [String: Any], pinnedResolvedPath: String? = nil, identity: FileIdentity? = nil) {
        let t = turn
        let dir = directory
        let external = isExternal
        if name == "Bash" {
            let run = LocalShellRun()
            shell = run
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let r = Self.bashDetailed(input["command"] as? String ?? "", dir: dir, run: run, keepTail: external)
                DispatchQueue.main.async {
                    guard let self, self.turn == t else { return }
                    self.shell = nil
                    self.finishTool(id, r.shown, error: !r.ok, toModel: r.model)
                }
            }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let (out, ok) = Self.file(name, input, dir: dir, external: external, pinnedResolvedPath: pinnedResolvedPath, identity: identity)
            DispatchQueue.main.async {
                guard let self, self.turn == t else { return }
                self.finishTool(id, out, error: !ok)
            }
        }
    }

    /// 盯一張強制詢問的卡：連續無人看管超過期限就當成拒絕。卡被回答、收回、這輪停止時 approvals 裡就沒有它，自然結束。
    /// 用輪詢是因為模式可能在等待途中切換：中途回來就重新計時，離開才開始算。
    private func watchForcedApproval(_ rid: String, unattendedSince: Date?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + min(approvalPollInterval, unattendedApprovalLimit)) { [weak self] in
            guard let self, let waiting = self.approvals[rid] else { return }
            guard self.isUnattended() else { return self.watchForcedApproval(rid, unattendedSince: nil) }
            let since = unattendedSince ?? Date()
            guard Date().timeIntervalSince(since) >= self.unattendedApprovalLimit else { return self.watchForcedApproval(rid, unattendedSince: since) }
            self.approvals.removeValue(forKey: rid)
            let minutes = max(1, Int((self.unattendedApprovalLimit / 60).rounded()))
            let command = String((waiting.input["command"] as? String ?? waiting.input["file_path"] as? String ?? "").prefix(200))
            let message = "無人看管期間，這個確認等了 \(minutes) 分鐘沒有人回答，已當成拒絕，沒有執行：\(waiting.name) \(command)。需要執行的話，請等使用者回來確認，或改用不會碰到禁止規則的做法。"
            EventLog.log("本機模型", "強制詢問逾時，當成拒絕（\(waiting.name)）")
            self.emit?(["type": "control_cancel_request", "request_id": rid, "codenv_note": L("無人看管期間沒有人回答，已當成拒絕")])
            // 結果帶著原因收尾：派工者收到的完成通知就是這段文字
            self.blockedStopTurn(waiting.id, message: message)
        }
    }

    /// 拒絕：跟 Claude Code 一樣這一輪就停下來等使用者（實測這個模型被拒絕後會假裝沒事、換個指令再試）
    private func denied(_ id: String) {
        let res: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id, "content": "使用者拒絕", "is_error": true]]]]
        emit?(res); record(res)
        for c in calls {
            messages.append(["role": "tool", "tool_call_id": c.id,
                             "content": c.id == id ? "The user denied this tool call. Wait for the user's next instruction." : "Skipped: the user denied an earlier tool call."])
        }
        calls.removeAll()
        emit?(["type": "user", "message": ["role": "user", "content": "[Request interrupted by user for tool use]"]])
        emit?(["type": "result", "subtype": "error_during_execution", "is_error": true, "duration_ms": ms()])
        done()
    }

    /// PreToolUse hook 回傳 continue: false：擋下並中止本輪（不跑同批剩餘工具、不再送下一輪），行為比照使用者拒絕（00.09.52 v2 #5）
    private func blockedStopTurn(_ id: String, message: String) {
        let res: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id, "content": message, "is_error": true]]]]
        emit?(res); record(res)
        for c in calls {
            messages.append(["role": "tool", "tool_call_id": c.id,
                             "content": c.id == id ? message : "Skipped: an earlier tool call was stopped by hook."])
        }
        calls.removeAll()
        emit?(["type": "user", "message": ["role": "user", "content": "[Request interrupted by user for tool use]"]])
        emit?(["type": "result", "subtype": "error_during_execution", "is_error": true, "result": message, "duration_ms": ms()])
        done()
    }

    static let externalToolResultCharLimit = 12_000

    /// 外部模型的工具結果太長時保留頭 60%、尾 40%、中間註明省略幾字（編譯錯誤與執行結果的重點常在尾端）。
    /// Read 自己已限在上限內並用 offset 續讀，不會走到這裡。
    static func truncateToolResultForModel(_ text: String, external: Bool) -> String {
        guard external, text.count > externalToolResultCharLimit else { return text }
        let headCount = externalToolResultCharLimit * 6 / 10
        let tailCount = externalToolResultCharLimit - headCount
        let omitted = text.count - headCount - tailCount
        return String(text.prefix(headCount)) + "\n…（中間省略 \(omitted) 字）…\n" + String(text.suffix(tailCount))
    }

    /// 一個工具做完：畫面上放結果，對話裡記給模型看的版本，接著做下一個
    private func finishTool(_ id: String, _ shown: String, error: Bool, toModel: String? = nil) {
        let res: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id, "content": shown, "is_error": error]]]]
        emit?(res); record(res)
        let modelContent = Self.truncateToolResultForModel(toModel ?? shown, external: isExternal)
        if let call = calls.first, call.id == id, !error {
            toolLoop.succeeded(call.name, args: call.args)
            if call.name == "Bash" {
                toolNotes[messages.count] = "結束代碼 0"
            } else if call.name == "Write",
                      let args = (try? JSONSerialization.jsonObject(with: Data(call.args.utf8))) as? [String: Any],
                      let source = args["content"] as? String {
                let lines = source.reduce(0) { $0 + ($1.isLineBreak ? 1 : 0) } + (source.last?.isLineBreak == false ? 1 : 0)
                toolNotes[messages.count] = "共 \(lines) 行"
            }
        }
        messages.append(["role": "tool", "tool_call_id": id, "content": modelContent])
        calls.removeAll { $0.id == id }
        nextTool()
    }

    static let externalDefaultSystemPrompt = "請一律使用台灣繁體中文回答。"

    private func systemPrompt() -> String {
        if isExternal {
            var s = Self.externalDefaultSystemPrompt
            if Self.info(model).tools {
                s += "\n工作資料夾：" + directory + "。需要看檔案或執行指令時，用提供的工具（路徑用絕對路徑），不要叫使用者貼檔案。"
                if mode == "plan" {
                    s += "\n現在是規劃模式：只能讀檔，不能改東西或跑指令。"
                }
            }
            return s
        }
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd EEEE"; df.locale = Locale(identifier: "zh_TW")
        var s = """
        你是在使用者 Mac 上執行的本機 AI 助手（\(Self.name(model))），由 codenv 工作台呼叫。
        一律用繁體中文（台灣用語）回答，語氣自然、冷靜，先講重點，不要過度條列。
        工作資料夾：\(directory)
        今天：\(df.string(from: Date()))
        不確定的事實直接說不確定，不要編造。
        """ + nameLine()
        if Self.info(model).tools {
            s += "\n要看檔案、跑指令、建立或修改檔案時，用提供的工具；路徑用絕對路徑。工具結果回來之前不要假設結果。"
            s += "\n「這個專案」就是工作資料夾；只給檔名沒給路徑時，先自己在工作資料夾裡找，不要反問使用者。"
        } else {
            s += "\n你沒有讀檔、跑指令的工具：要看檔案內容就請使用者貼上來。"
        }
        if mode == "plan" { s += "\n現在是規劃模式：只能讀檔，不能改東西或跑指令；先把計畫講清楚。" }
        let unattendedCtrl = UnattendedModeController.shared
        if unattendedCtrl.mode == .unattended {
            s += "\n" + UnattendedModeStore.startupSystemPromptNote(mode: unattendedCtrl.mode, stateFilePath: unattendedCtrl.stateFile.path)
        }
        return s
    }

    // MARK: 工具

    static let toolNames = ["Read", "Write", "Edit", "Bash"]

    static func toolSpecs(plan: Bool, external: Bool = false) -> [[String: Any]] {
        func f(_ name: String, _ desc: String, _ props: [String: [String: String]], _ req: [String]) -> [String: Any] {
            ["type": "function", "function": ["name": name, "description": desc,
                                              "parameters": ["type": "object", "properties": props, "required": req]]]
        }
        let readDesc = external
            ? "Read a text file. Returns lines with line numbers (default 400 lines)."
            : "Read a text file. Returns lines with line numbers."
        let limitDesc = external
            ? "Number of lines, optional (default 400 lines)"
            : "Number of lines, optional (default 2000)"
        let read = f("Read", readDesc,
                     ["file_path": ["type": "string", "description": "Absolute path"],
                      "offset": ["type": "integer", "description": "First line (1-based), optional"],
                      "limit": ["type": "integer", "description": limitDesc]], ["file_path"])
        if plan { return [read] }
        return [read,
                f("Write", "Create or overwrite a file with the given content.",
                  ["file_path": ["type": "string", "description": "Absolute path"], "content": ["type": "string"]], ["file_path", "content"]),
                f("Edit", "Replace an exact string in a file. old_string must appear exactly once.",
                  ["file_path": ["type": "string", "description": "Absolute path"], "old_string": ["type": "string"], "new_string": ["type": "string"]],
                  ["file_path", "old_string", "new_string"]),
                f("Bash", "Run a shell command (zsh) in the working directory. Times out after 2 minutes.",
                  ["command": ["type": "string"], "description": ["type": "string", "description": "What the command does, in a few words"]], ["command"])]
    }

    /// target 在 root 裡面嗎：兩邊都解開 symlink 並標準化（去掉 . 和 ..；不存在的子路徑加 .. 也不能繞出去，跟 writeInside 同一套）
    /// 照系統實際開檔的順序解析路徑：逐段走，遇到存在的段先解開 symlink（含尚不存在目標的 dangling symlink）、之後的 ".." 再往上一層。
    /// （直接用 standardizedFileURL 會先把 ".." 消掉，"link/../secret" 會被誤判成在工作資料夾裡，實際卻讀到 symlink 目標的上一層。）
    static func kernelResolvedPath(_ p: String) -> String {
        var cur = "/"
        var hops = 40
        var parts = (p as NSString).pathComponents
        var idx = 0
        while idx < parts.count {
            let part = parts[idx]
            idx += 1
            if part == "/" || part == "." || part.isEmpty { continue }
            if part == ".." {
                cur = (cur as NSString).deletingLastPathComponent
                continue
            }
            let next = (cur as NSString).appendingPathComponent(part)
            var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
            if realpath(next, &buf) != nil {
                cur = String(cString: buf)
                continue
            }
            var st = stat()
            if hops > 0, Darwin.lstat(next, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                var linkBuf = [CChar](repeating: 0, count: Int(PATH_MAX))
                let len = Darwin.readlink(next, &linkBuf, linkBuf.count - 1)
                if len > 0 {
                    linkBuf[len] = 0
                    let target = String(cString: linkBuf)
                    hops -= 1
                    let remainingTail = Array(parts[idx...])
                    let expandedTarget = target.hasPrefix("/") ? target : (cur as NSString).appendingPathComponent(target)
                    cur = "/"
                    parts = (expandedTarget as NSString).pathComponents + remainingTail
                    idx = 0
                    continue
                }
            }
            cur = next
        }
        return cur
    }

    static func isInside(_ target: String, root: String) -> Bool {
        isInsideResolved(kernelResolvedPath(target), root: root)
    }

    static func isInsideResolved(_ resolvedTarget: String, root: String) -> Bool {
        let r = kernelResolvedPath(root)
        let base = r.hasSuffix("/") ? r : r + "/"
        return sameApprovedPath(r, resolvedTarget) || resolvedTarget.utf8.starts(with: base.utf8)
    }

    /// acceptEdits 資料夾內自動放行寫檔判斷（00.09.52 v2 #1：排除原始或解析路徑任一段是 `.claude` 或 `.git` 的目標，改成要問）。
    static func isWriteInside(_ input: [String: Any], root directory: String) -> Bool {
        let expanded = Self.path(input, directory)
        let lexical = LocalToolGate.lexicalStandardizedPath(expanded)
        // 照系統實際開檔的順序解析（先跟 symlink、再處理 ".."）
        let target = Self.kernelResolvedPath(expanded)
        return isWriteInsideResolved(lexical: lexical, resolved: target, root: directory)
    }

    static func isWriteInsideResolved(lexical: String, resolved target: String, root directory: String) -> Bool {
        if LocalToolGate.isProtectedFromAutoWrite(lexical) || LocalToolGate.isProtectedFromAutoWrite(target) {
            return false
        }
        let root = Self.kernelResolvedPath(directory)
        func contains(_ base: String, _ child: String) -> Bool {
            let prefix = base.hasSuffix("/") ? base : base + "/"
            return sameApprovedPath(base, child) || child.utf8.starts(with: prefix.utf8)
        }
        return contains(root, target) || contains("/private/tmp", target) || contains("/tmp", target)
    }

    static func path(_ input: [String: Any], _ dir: String) -> String {
        let p = (input["file_path"] as? String ?? "") as NSString
        let e = p.expandingTildeInPath
        return e.hasPrefix("/") ? e : (dir as NSString).appendingPathComponent(e)
    }

    enum FileIdentity: Equatable {
        case missing
        case existing(dev_t, ino_t)
        case invalid

        init(_ info: stat) {
            self = (info.st_mode & S_IFMT) == S_IFREG ? .existing(info.st_dev, info.st_ino) : .invalid
        }

        static func capture(_ path: String) -> Self {
            var info = stat()
            guard Darwin.lstat(path, &info) == 0 else {
                return errno == ENOENT ? .missing : .invalid
            }
            return Self(info)
        }
    }

    static func sameApprovedPath(_ original: String, _ current: String) -> Bool {
        original.utf8.elementsEqual(current.utf8)
    }

    struct NoFollowFileError: Error {
        let message: String
        let code: Int32
    }

    /// 逐層以 `openat(..., O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` 開啟已解析絕對路徑的父目錄，
    /// 絕不跟隨任何於檢查後被掉包進來的符號連結。
    static func openParentDirectoryNoFollow(
        for resolvedAbsolutePath: String,
        createMissing: Bool
    ) -> Result<(dirFd: Int32, fileName: String), NoFollowFileError> {
        guard resolvedAbsolutePath.hasPrefix("/"), !resolvedAbsolutePath.contains("\0") else {
            return .failure(NoFollowFileError(message: "路徑無效：\(resolvedAbsolutePath)", code: EINVAL))
        }
        let comps = resolvedAbsolutePath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let fileName = comps.last, !fileName.isEmpty, fileName != ".", fileName != ".." else {
            return .failure(NoFollowFileError(message: "目標路徑不是檔案：\(resolvedAbsolutePath)", code: EISDIR))
        }
        let parentComps = comps.dropLast()
        for comp in parentComps where comp == "." || comp == ".." {
            return .failure(NoFollowFileError(message: "路徑含未正規化的相對段：\(resolvedAbsolutePath)", code: EINVAL))
        }

        var curFd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard curFd >= 0 else {
            let err = errno
            return .failure(NoFollowFileError(message: "無法開啟根目錄（\(String(cString: strerror(err)))）", code: err))
        }

        for comp in parentComps {
            var nextFd = Darwin.openat(curFd, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFd < 0 {
                let firstErr = errno
                if createMissing && firstErr == ENOENT {
                    let mkRC = Darwin.mkdirat(curFd, comp, 0o755)
                    if mkRC != 0 && errno != EEXIST {
                        let mkErr = errno
                        _ = Darwin.close(curFd)
                        return .failure(NoFollowFileError(message: "無法建立目錄「\(comp)」（\(String(cString: strerror(mkErr)))）", code: mkErr))
                    }
                    nextFd = Darwin.openat(curFd, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    if nextFd < 0 {
                        let retryErr = errno
                        _ = Darwin.close(curFd)
                        if retryErr == ELOOP {
                            return .failure(NoFollowFileError(message: "父目錄含未核准的符號連結（安全拒絕）：\(resolvedAbsolutePath)", code: retryErr))
                        }
                        return .failure(NoFollowFileError(message: "無法開啟目錄「\(comp)」（\(String(cString: strerror(retryErr)))）", code: retryErr))
                    }
                } else {
                    _ = Darwin.close(curFd)
                    if firstErr == ELOOP {
                        return .failure(NoFollowFileError(message: "父目錄含未核准的符號連結（安全拒絕）：\(resolvedAbsolutePath)", code: firstErr))
                    }
                    return .failure(NoFollowFileError(message: "無法存取父目錄（\(String(cString: strerror(firstErr)))）：\(resolvedAbsolutePath)", code: firstErr))
                }
            }
            _ = Darwin.close(curFd)
            curFd = nextFd
        }
        return .success((curFd, fileName))
    }

    private static func readAllRegularFileNoFollow(parentFd: Int32, fileName: String, identity: FileIdentity, displayPath: String) -> Result<(data: Data, mode: mode_t), NoFollowFileError> {
        let fd = Darwin.openat(parentFd, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP {
                return .failure(NoFollowFileError(message: "目標為符號連結且已變更（安全拒絕）：\(displayPath)", code: err))
            }
            if err == ENOENT {
                return .failure(NoFollowFileError(message: "沒有這個檔案：\(displayPath)", code: err))
            }
            return .failure(NoFollowFileError(message: "讀不了（\(String(cString: strerror(err)))）：\(displayPath)", code: err))
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            let err = errno
            return .failure(NoFollowFileError(message: "讀不了（\(String(cString: strerror(err)))）：\(displayPath)", code: err))
        }
        guard FileIdentity(st) == identity, identity != .invalid else {
            return .failure(NoFollowFileError(message: "目標檔案身分已變更", code: ESTALE))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .failure(NoFollowFileError(message: "讀不了（不是一般檔案）：\(displayPath)", code: EINVAL))
        }

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 32768)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                data.append(contentsOf: buf[0..<n])
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                let err = errno
                return .failure(NoFollowFileError(message: "讀不了（\(String(cString: strerror(err)))）：\(displayPath)", code: err))
            }
        }
        return .success((data, st.st_mode & 0o777))
    }

    /// 在已驗證的父目錄 fd 內以暫存檔＋`renameat` 原子寫入，避免任何符號連結掉包寫入受保護檔案。
    private static func writeAtomicallyNoFollow(in parentFd: Int32, fileName: String, data: Data, mode: mode_t, identity: FileIdentity, displayPath: String) -> String? {
        let tmpName = ".codenv-tmp-\(UUID().uuidString.lowercased())"
        let tmpFd = Darwin.openat(parentFd, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard tmpFd >= 0 else {
            return "寫不進去（\(String(cString: strerror(errno)))）：\(displayPath)"
        }

        var writeError: String?
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            let total = rawBuf.count
            while offset < total {
                let n = Darwin.write(tmpFd, base.advanced(by: offset), total - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    writeError = "寫不進去（\(String(cString: strerror(errno)))）：\(displayPath)"
                    break
                }
            }
        }
        if writeError == nil, identity != .missing, Darwin.fchmod(tmpFd, mode) != 0 {
            writeError = "寫不進去（設定權限失敗：\(String(cString: strerror(errno)))）：\(displayPath)"
        }
        if Darwin.close(tmpFd) != 0, writeError == nil {
            writeError = "寫不進去（關閉暫存檔失敗：\(String(cString: strerror(errno)))）：\(displayPath)"
        }
        if let writeError {
            _ = Darwin.unlinkat(parentFd, tmpName, 0)
            return writeError
        }

        // 新檔用排他發布，既有檔在替換前再核對一次身分。
        let rc: Int32
        if identity == .missing {
            rc = Darwin.renameatx_np(parentFd, tmpName, parentFd, fileName, UInt32(RENAME_EXCL))
        } else {
            var target = stat()
            guard Darwin.fstatat(parentFd, fileName, &target, AT_SYMLINK_NOFOLLOW) == 0,
                  FileIdentity(target) == identity else {
                _ = Darwin.unlinkat(parentFd, tmpName, 0)
                return "目標檔案身分已變更"
            }
            rc = Darwin.renameat(parentFd, tmpName, parentFd, fileName)
        }
        guard rc == 0 else {
            let err = errno
            _ = Darwin.unlinkat(parentFd, tmpName, 0)
            return "寫不進去（\(String(cString: strerror(err)))）：\(displayPath)"
        }

        return nil
    }

    /// Read／Write／Edit（使用已解析實際路徑並以 `openat`＋`O_NOFOLLOW` 操作，消除檢查與開檔間的符號連結競態）
    static func file(_ name: String, _ input: [String: Any], dir: String, external: Bool = false, pinnedResolvedPath: String? = nil, identity: FileIdentity? = nil) -> (String, Bool) {
        guard let rawPath = input["file_path"] as? String, !rawPath.isEmpty else {
            return ("缺少 file_path", false)
        }
        let p = pinnedResolvedPath ?? kernelResolvedPath(path(input, dir))
        let expected = identity ?? FileIdentity.capture(p)
        guard expected != .invalid else { return ("目標檔案身分無法確認", false) }
        switch name {
        case "Read":
            let parentFd: Int32
            let fileName: String
            switch openParentDirectoryNoFollow(for: p, createMissing: false) {
            case .success(let opened):
                parentFd = opened.dirFd
                fileName = opened.fileName
            case .failure(let err):
                return (err.code == ENOENT ? "沒有這個檔案：\(p)" : err.message, false)
            }
            defer { _ = Darwin.close(parentFd) }

            let s: String
            switch readAllRegularFileNoFollow(parentFd: parentFd, fileName: fileName, identity: expected, displayPath: p) {
            case .success(let loaded):
                guard let decoded = String(data: loaded.data, encoding: .utf8) else {
                    return ("讀不了（不是文字檔？）：\(p)", false)
                }
                s = decoded
            case .failure(let err):
                return (err.message, false)
            }

            let lines = s.textLines()
            let from = max(1, (input["offset"] as? NSNumber)?.intValue ?? 1)
            let defaultLimit = external ? 400 : 2000
            let count = max(1, (input["limit"] as? NSNumber)?.intValue ?? defaultLimit)
            guard from <= lines.count else { return ("檔案只有 \(lines.count) 行", true) }
            let end = from + min(count, lines.count - from + 1) - 1   // 先夾住再加：limit 給 Int.max 會溢位當掉
            if external {
                let charCap = externalToolResultCharLimit
                var out = ""
                var outCount = 0
                var lastShown = from - 1
                for i in from...end {
                    let l = lines[i - 1]
                    let formatted = String(format: "%6d\t", i) + (l.count > 2000 ? String(l.prefix(2000)) + "…" : String(l)) + "\n"
                    let formattedCount = formatted.count
                    let remainingAfterThis = lines.count - i
                    let suffixReserve = remainingAfterThis > 0
                        ? "…（還有 \(remainingAfterThis) 行沒顯示，用 offset=\(i + 1) 繼續讀）".count
                        : 0
                    if !out.isEmpty, outCount + formattedCount + suffixReserve > charCap {
                        break
                    }
                    if out.isEmpty, formattedCount + suffixReserve > charCap {
                        let avail = max(0, charCap - suffixReserve - 1)
                        out = String(formatted.prefix(avail)) + "\n"
                        lastShown = i
                        break
                    }
                    out += formatted
                    outCount += formattedCount
                    lastShown = i
                }
                let remaining = lines.count - lastShown
                if remaining > 0 {
                    out += "…（還有 \(remaining) 行沒顯示，用 offset=\(lastShown + 1) 繼續讀）"
                }
                return (out, true)
            }
            var out = ""
            for i in from...end {
                let l = lines[i - 1]
                out += String(format: "%6d\t", i) + (l.count > 2000 ? String(l.prefix(2000)) + "…" : String(l)) + "\n"
                if out.count > 100_000 { out += "…（太長，後面截掉）"; break }
            }
            return (out, true)
        case "Write":
            guard let c = input["content"] as? String else { return ("缺少 content（要寫入的內容，要空檔案就給空字串）；沒有動檔案", false) }      // 缺欄位當成空字串會把既有檔案清空
            let parentFd: Int32
            let fileName: String
            switch openParentDirectoryNoFollow(for: p, createMissing: true) {
            case .success(let opened):
                parentFd = opened.dirFd
                fileName = opened.fileName
            case .failure(let err):
                return (err.message, false)
            }
            defer { _ = Darwin.close(parentFd) }

            var fileMode: mode_t = 0o600
            var existingStat = stat()
            if Darwin.fstatat(parentFd, fileName, &existingStat, AT_SYMLINK_NOFOLLOW) == 0 {
                guard FileIdentity(existingStat) == expected else { return ("目標檔案身分已變更", false) }
                let fmt = existingStat.st_mode & S_IFMT
                if fmt == S_IFLNK {
                    return ("目標為符號連結且已變更（安全拒絕）：\(p)", false)
                }
                if fmt != S_IFREG {
                    return ("寫不進去（目標不是一般檔案）：\(p)", false)
                }
                fileMode = existingStat.st_mode & 0o777
            } else if errno != ENOENT {
                return ("寫不進去（\(String(cString: strerror(errno)))）：\(p)", false)
            } else if expected != .missing { return ("目標檔案已消失", false) }

            if let writeErr = writeAtomicallyNoFollow(in: parentFd, fileName: fileName, data: Data(c.utf8), mode: fileMode, identity: expected, displayPath: p) {
                return (writeErr, false)
            }
            return ("已寫入 \(p)", true)
        case "Edit":
            let parentFd: Int32
            let fileName: String
            switch openParentDirectoryNoFollow(for: p, createMissing: false) {
            case .success(let opened):
                parentFd = opened.dirFd
                fileName = opened.fileName
            case .failure(let err):
                return (err.code == ENOENT ? "沒有這個檔案：\(p)" : err.message, false)
            }
            defer { _ = Darwin.close(parentFd) }

            let s: String
            let fileMode: mode_t
            switch readAllRegularFileNoFollow(parentFd: parentFd, fileName: fileName, identity: expected, displayPath: p) {
            case .success(let loaded):
                guard let decoded = String(data: loaded.data, encoding: .utf8) else {
                    return ("沒有這個檔案：\(p)", false)
                }
                s = decoded
                fileMode = loaded.mode
            case .failure(let err):
                return (err.message, false)
            }

            let old = input["old_string"] as? String ?? ""
            guard let new = input["new_string"] as? String else { return ("缺少 new_string（要刪掉就給空字串）；沒有動檔案", false) }      // 缺欄位當成空字串會把 old_string 整段刪掉
            guard !old.isEmpty else { return ("old_string 是空的", false) }
            let n = s.components(separatedBy: old).count - 1
            if n == 0, crlfHidesMatch(in: s, old: old) {
                return ("檔案裡找不到 old_string：這個檔案用 Windows 換行（CRLF），跨行的 old_string 和 new_string 裡，換行要寫成 \\r\\n。沒有動檔案", false)
            }
            guard n == 1 else { return (n == 0 ? "檔案裡找不到 old_string" : "old_string 出現 \(n) 次，要剛好一次", false) }
            let replaced = s.replacingOccurrences(of: old, with: new)
            if let writeErr = writeAtomicallyNoFollow(in: parentFd, fileName: fileName, data: Data(replaced.utf8), mode: fileMode, identity: expected, displayPath: p) {
                return (writeErr, false)
            }
            return ("已修改 \(p)", true)
        default:
            return ("沒有這個工具", false)
        }
    }

    /// Edit 找不到時：是不是只差在換行（Read 給模型看的內容沒有 \r，它不會知道檔案是 CRLF）
    private static func crlfHidesMatch(in text: String, old: String) -> Bool {
        guard text.utf8.contains(0x0d) else { return false }
        func unified(_ s: String) -> String { s.replacingOccurrences(of: "\r\n", with: "\n") }
        return unified(text).contains(unified(old))
    }

    static var bashTimeout: TimeInterval = 120       // 測試可以改短
    /// Bash：登入 shell、工作資料夾裡跑，2 分鐘到就停；輸出（含錯誤輸出）最多 3 萬字
    /// keepTail（外部模型用）：輸出太長時畫面照舊只顯示前 3 萬字，另外回一份給模型看的版本，把最後 4 萬位元組的尾巴也留著
    /// （編譯錯誤、測試結果的重點常在尾端），之後由 truncateToolResultForModel 取頭 60%／尾 40%。
    static func bashDetailed(_ command: String, dir: String, run: LocalShellRun, keepTail: Bool) -> (shown: String, model: String?, ok: Bool) {
        let p = run.process
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-l", "-c", command]
        p.currentDirectoryURL = URL(fileURLWithPath: dir)
        var env: [String: String] = [:]
        for kv in Workspace.environment() { if let i = kv.firstIndex(of: "=") { env[String(kv[..<i])] = String(kv[kv.index(after: i)...]) } }
        env["CODENV_UNATTENDED_FILE"] = UnattendedModeController.shared.stateFile.path
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        do { guard try run.launch() else { return ("（還沒開始就被停掉了）", nil, false) } }
        catch { return ("開不了 zsh：\(error.localizedDescription)", nil, false) }
        let timer = DispatchWorkItem {
            guard p.isRunning else { return }
            run.stop()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + bashTimeout, execute: timer)
        // 不用 readDataToEndOfFile：指令留了背景程序（`sleep 500 & echo hi`）時它握著管子，讀到底要等它結束。
        // 改成邊跑邊收，zsh 結束後再等 0.3 秒收尾巴就交差，背景程序照跑
        // 收的時候就設上限（3 萬字最多 12 萬 bytes）：超過的照讀、照丟（不讀的話管子塞滿，指令會卡住），免得 `yes` 之類兩分鐘內把記憶體吃光
        let lock = NSLock()
        var data = Data()
        var dropped = false
        var tailData = Data()
        var totalBytes = 0
        let tailCap = 40_000
        let cap = 120_000
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }   // 讀到底了
            lock.lock()
            totalBytes += d.count
            if keepTail {
                tailData.append(d)
                if tailData.count > tailCap { tailData = Data(tailData.suffix(tailCap)) }
            }
            let room = cap - data.count
            if room > 0 { data.append(d.prefix(room)) }
            if d.count > max(0, room) { dropped = true }
            lock.unlock()
        }
        let leftRunning = !run.waitUntilFinished()
        timer.cancel()
        Thread.sleep(forTimeInterval: 0.3)
        pipe.fileHandleForReading.readabilityHandler = nil
        lock.lock(); let got = data; let wasDropped = dropped; let tailGot = tailData; let totalGot = totalBytes; lock.unlock()
        var out = String(decoding: got, as: UTF8.self)
        var modelOut: String?
        if out.count > 30_000 || wasDropped {
            if keepTail {
                // 說明放在最前面：之後取頭尾時中間會被挖掉，放中間會看不到
                modelOut = wasDropped
                    ? "（輸出共 \(totalGot) 位元組，超過讀取上限，下面只有開頭和結尾，中間已丟棄）\n" + String(out.prefix(30_000)) + "\n…\n" + String(decoding: tailGot, as: UTF8.self)
                    : out
            }
            out = String(out.prefix(30_000)) + "\n…（輸出太長，後面截掉）"
        }
        out = out.trimmingCharacters(in: .newlines)
        modelOut = modelOut?.trimmingCharacters(in: .newlines)
        // 沒停乾淨時 zsh 可能還活著，這時讀結束碼會當掉
        let code = p.isRunning ? -1 : p.terminationStatus
        var suffix = ""
        if leftRunning { suffix = "（停不掉：有程序可能還在背景跑）" }
        else if p.terminationReason == .uncaughtSignal { suffix = "（被停掉了）" }
        else if code != 0 { suffix = "（結束代碼 \(code)）" }
        if !suffix.isEmpty {
            out += (out.isEmpty ? "" : "\n") + suffix
            if let m = modelOut { modelOut = m + "\n" + suffix }
        }
        return (out.isEmpty ? "（沒有輸出）" : out, modelOut, code == 0 && !leftRunning)
    }

    // MARK: 讀出來

    /// 串流的文字／思考：同一種連續的算一則；換種類就收尾
    private func chunk(_ kind: String, _ t: String) {
        guard !t.isEmpty else { return }
        if open?.kind != kind {
            // 開頭的空行不要（跳過思考時會先吐換行）
            if open == nil, t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
            closeOpen()
            let id = "local-" + UUID().uuidString.prefix(8).lowercased()
            open = (id, kind, "")
            openParagraphBuffer = ""
            emit?(stream(["type": "message_start", "message": ["id": id, "role": "assistant"]], id))
            emit?(stream(["type": "content_block_start", "index": 0, "content_block": kind == "text" ? ["type": "text", "text": ""] : ["type": "thinking", "thinking": ""]], id))
        }
        open?.text += t
        guard let id = open?.id else { return }
        if isExternal {
            openParagraphBuffer += t
            if openParagraphBuffer.contains(where: \.isLineBreak) {
                let parts = openParagraphBuffer.textLines()
                let completed = parts.dropLast().map(String.init).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                openParagraphBuffer = String(parts.last ?? "")
                if !completed.isEmpty {
                    S2T.prewarmOpenCC(paragraphs: completed)
                }
            }
        }
        let shown = isExternal ? S2T.convert(t) : t
        emit?(stream(["type": "content_block_delta", "index": 0, "delta": kind == "text" ? ["type": "text_delta", "text": shown] : ["type": "thinking_delta", "thinking": shown]], id))
    }

    private func closeOpen() {
        guard let o = open else { return }
        open = nil
        let pendingTail = openParagraphBuffer
        openParagraphBuffer = ""
        // 完整內容要在 content_block_stop 之前送：畫面收到 stop 就把那塊標成完成，之後來的整則會當成新的一塊（思考會畫兩次）
        let body = o.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isExternal, !pendingTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let lastSegment = body.textLines().last.map(String.init) ?? pendingTail
            S2T.prewarmOpenCC(paragraphs: [lastSegment])
        }
        if !body.isEmpty {
            let block: [String: Any] = o.kind == "text" ? ["type": "text", "text": body] : ["type": "thinking", "thinking": body]
            var msg: [String: Any] = ["id": o.id, "role": "assistant", "content": [block]]
            // 上下文大小（ContextSize 看 input_tokens）
            if let u = usage { msg["usage"] = ["input_tokens": u["prompt_tokens"] ?? 0, "output_tokens": u["completion_tokens"] ?? 0] }
            let rawEvent: [String: Any] = ["type": "assistant", "message": msg]
            record(rawEvent)
            if isExternal {
                // 不在主執行緒同步開 opencc（可能卡 ~1.9 秒），改用非阻塞快取／字表並背景預熱；
                // 完成後的區塊無法再被畫面換掉，這是已知取捨，歷史重載會是完整 OpenCC 版。
                let shownBody = S2T.convertCachedOrTable(body)
                let shownBlock: [String: Any] = o.kind == "text" ? ["type": "text", "text": shownBody] : ["type": "thinking", "thinking": shownBody]
                var shownMsg = msg
                shownMsg["content"] = [shownBlock]
                emit?(["type": "assistant", "message": shownMsg])
            } else {
                emit?(rawEvent)
            }
        }
        emit?(stream(["type": "content_block_stop", "index": 0], o.id))
        emit?(stream(["type": "message_stop"], o.id))
    }

    private func toolUse(_ id: String, _ name: String, _ input: [String: Any]) -> [String: Any] {
        ["type": "assistant", "message": ["id": "local-tool-" + id, "role": "assistant", "content": [["type": "tool_use", "id": id, "name": name, "input": input]]]]
    }

    private func stream(_ event: [String: Any], _ msgID: String) -> [String: Any] {
        ["type": "stream_event", "event": event, "api_message_id": msgID]
    }

    /// 用假 OpenAI 相容回應測長度截斷：執行 Bash 工具的副作用路徑必須完全不被呼叫。
    static func runToolTruncationSelfTest(in dir: URL, out: String) -> Bool {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sentinel = dir.appendingPathComponent("truncated-tool-ran")
        let command = "touch " + sentinel.path
        let args = (try? JSONSerialization.data(withJSONObject: ["command": command]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let fakeResponse: [String: Any] = ["choices": [["finish_reason": "length", "delta": ["tool_calls": [[
            "index": 0, "id": "fake-truncated-call", "function": ["name": "Bash", "arguments": args]
        ]]]]]]
        let choice = (fakeResponse["choices"] as? [[String: Any]])?.first ?? [:]
        let reason = choice["finish_reason"] as? String
        let calls = ((choice["delta"] as? [String: Any])?["tool_calls"] as? [[String: Any]] ?? []).map { call -> (id: String, name: String, args: String) in
            let function = call["function"] as? [String: Any] ?? [:]
            return (call["id"] as? String ?? "fake", function["name"] as? String ?? "", function["arguments"] as? String ?? "{}")
        }
        let bridge = LocalBridge(session: UUID(), directory: dir.path, model: "fake")
        var events: [[String: Any]] = []
        bridge.emit = { events.append($0) }
        bridge.replied(calls, finishReason: reason, continueAfterTruncation: false)
        let hasErrorResult = events.contains { event in
            guard event["type"] as? String == "user",
                  let message = event["message"] as? [String: Any],
                  let block = (message["content"] as? [[String: Any]])?.first,
                  block["type"] as? String == "tool_result" else { return false }
            return block["content"] as? String == truncatedToolError && block["is_error"] as? Bool == true
        }
        let hasVisibleNotice = events.contains { $0["type"] as? String == "system" && $0["status"] as? String == "tool_calls_truncated" && $0["message"] as? String == truncatedToolError }
        let blocked = shouldRejectToolBatch(finishReason: reason, toolCount: calls.count)
        let safeFinishAllowed = !shouldRejectToolBatch(finishReason: "tool_calls", toolCount: 1)
        let textOnlyAllowed = !shouldRejectToolBatch(finishReason: "length", toolCount: 0)
        let noSideEffect = !FileManager.default.fileExists(atPath: sentinel.path)
        let values: [(String, Bool)] = [
            ("length_finish_reason_blocks_tool_batch", blocked),
            ("truncated_tool_returns_error", hasErrorResult),
            ("truncation_notice_is_visible", hasVisibleNotice),
            ("truncated_bash_was_not_run", noSideEffect),
            ("complete_tool_finish_reason_is_allowed", safeFinishAllowed),
            ("length_without_tools_is_not_blocked", textOnlyAllowed)
        ]
        let text = values.map { "\($0.0)=\($0.1)" }.joined(separator: "\n") + "\n"
        try? text.write(toFile: out, atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: bridge.transcriptURL)
        return values.allSatisfy(\.1)
    }

    /// Fake tool turn verifies ⌃ Enter is consumed after tools without cancelling the turn or its pending calls.
    static func runSteerSelfTest(in dir: URL, out: String) -> Bool {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let bridge = LocalBridge(session: UUID(), directory: dir.path, model: "fake")
        var events: [[String: Any]] = []
        bridge.emit = { events.append($0) }
        bridge.busy = true
        bridge.turn = 7
        bridge.calls = [("tool-1", "Read", "{}")]
        bridge.queue = [
            ("later", "later", ["role": "user", "content": "later"]),
            ("urgent", "urgent", ["role": "user", "content": "urgent"])
        ]
        bridge.steer("urgent")
        let steeringDidNotInterrupt = bridge.busy && bridge.turn == 7 && bridge.calls.count == 1 && bridge.queue.first?.uuid == "urgent"
        bridge.calls.removeAll()
        let consumed = bridge.consumeSteeredMessage()
        let appended = (bridge.messages.last?["content"] as? String) == "urgent"
        let replayed = events.contains { $0["type"] as? String == "user" && $0["isReplay"] as? Bool == true && $0["uuid"] as? String == "urgent" }
        let queuedOrderKept = bridge.queue.map(\.uuid) == ["later"]
        let remainsInSameTurn = bridge.busy && bridge.turn == 7
        let values: [(String, Bool)] = [
            ("steer_does_not_interrupt_tools", steeringDidNotInterrupt),
            ("steered_message_consumed_after_tool_batch", consumed),
            ("steered_message_added_to_next_model_context", appended),
            ("steered_bubble_replayed_into_chat", replayed),
            ("other_queued_messages_keep_order", queuedOrderKept),
            ("current_turn_remains_active", remainsInSameTurn)
        ]
        let text = values.map { "\($0.0)=\($0.1)" }.joined(separator: "\n") + "\n"
        try? text.write(toFile: out, atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: bridge.transcriptURL)
        return values.allSatisfy(\.1)
    }

    /// 送給模型的使用者訊息：看得懂圖的模型有附圖就照 OpenAI 格式（文字＋data URL 圖片）送，其他的只送文字
    private static func content(_ msg: [String: Any], vision: Bool) -> Any {
        let blocks = msg["content"] as? [[String: Any]] ?? []
        guard vision, blocks.contains(where: { $0["type"] as? String == "image" }) else { return text(msg) }
        return blocks.compactMap { b -> [String: Any]? in
            switch b["type"] as? String {
            case "text": return ["type": "text", "text": b["text"] as? String ?? ""]
            case "image":
                guard let src = b["source"] as? [String: Any], let d = src["data"] as? String else { return nil }
                return ["type": "image_url", "image_url": ["url": "data:\(src["media_type"] as? String ?? "image/png");base64,\(d)"]]
            default: return nil
            }
        }
    }

    /// Claude 格式的訊息內容 → 純文字（這個模型看不到圖）
    private static func text(_ msg: [String: Any]) -> String {
        if let s = msg["content"] as? String { return s }
        var parts: [String] = []
        for b in msg["content"] as? [[String: Any]] ?? [] {
            if b["type"] as? String == "text", let t = b["text"] as? String { parts.append(t) }
            if b["type"] as? String == "image" { parts.append("（使用者附了一張圖片，但你看不到圖片；需要的話請使用者用文字描述）") }
        }
        return parts.joined(separator: "\n")
    }

    /// 重開 App 接回對話：從自己記的紀錄排回 OpenAI 格式（思考不送回去）
    private static func rebuild(_ url: URL, vision: Bool) -> [[String: Any]] {
        guard let d = try? Data(contentsOf: url) else { return [] }
        var out: [[String: Any]] = []
        var waiting: [String] = []   // 要了工具還沒有結果的
        func closeTools() {
            for id in waiting { out.append(["role": "tool", "tool_call_id": id, "content": "(no result)"]) }
            waiting.removeAll()
        }
        // 中斷或失敗的那輪紀錄裡沒有回答：補一則 assistant，不要連續兩個 user（很多本機模型的範本不接受）
        func alternate() {
            if out.last?["role"] as? String == "user" { out.append(["role": "assistant", "content": "[Request interrupted by user]"]) }
        }
        for raw in d.split(separator: 0x0a) {
            guard let o = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else { continue }
            // 自動壓縮過（LocalCompact.swift）：從最後一次的摘要接著算，前面的不送
            if o["type"] as? String == "system", o["subtype"] as? String == "compact_boundary" { out.removeAll(); waiting.removeAll(); continue }
            if o["isCompactSummary"] as? Bool == true, let s = (o["message"] as? [String: Any])?["content"] as? String {
                out.append(["role": "user", "content": s]); out.append(["role": "assistant", "content": LocalCompact.ack]); continue
            }
            guard let msg = o["message"] as? [String: Any] else { continue }
            let blocks = msg["content"] as? [[String: Any]] ?? []
            switch o["type"] as? String {
            case "user":
                if let s = msg["content"] as? String {
                    if s != "[Request interrupted by user]" { closeTools(); alternate(); out.append(["role": "user", "content": s]) }
                    continue
                }
                let results = blocks.filter { $0["type"] as? String == "tool_result" }
                for r in results {
                    let id = r["tool_use_id"] as? String ?? ""
                    waiting.removeAll { $0 == id }
                    out.append(["role": "tool", "tool_call_id": id, "content": r["content"] as? String ?? ""])
                }
                if results.isEmpty { closeTools(); alternate(); out.append(["role": "user", "content": content(msg, vision: vision)]) }
            case "assistant":
                for b in blocks {
                    switch b["type"] as? String {
                    case "text":
                        closeTools()
                        out.append(["role": "assistant", "content": b["text"] as? String ?? ""])
                    case "tool_use":
                        let id = b["id"] as? String ?? UUID().uuidString
                        let args = (try? JSONSerialization.data(withJSONObject: b["input"] ?? [:])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                        let call: [String: Any] = ["id": id, "type": "function", "function": ["name": b["name"] as? String ?? "", "arguments": args]]
                        // 接在前一則助手訊息後面（同一次回覆的文字＋工具）；前面已經有工具結果就另開一則
                        if var last = out.last, last["role"] as? String == "assistant" {
                            last["tool_calls"] = (last["tool_calls"] as? [[String: Any]] ?? []) + [call]
                            out[out.count - 1] = last
                        } else {
                            out.append(["role": "assistant", "content": "", "tool_calls": [call]])
                        }
                        waiting.append(id)
                    default:
                        break
                    }
                }
            default:
                break
            }
        }
        closeTools()
        alternate()     // 最後一則是 user（上次失敗或中斷、沒有回答就關了）：補 assistant，下一則送出才不會連續兩個 user
        return out
    }

    /// 記一筆進自己的紀錄檔（只記訊息；太長的工具結果截掉，重開才不會慢）
    private func record(_ obj: [String: Any]) {
        var obj = obj
        obj["timestamp"] = obj["timestamp"] ?? Transcripts.stamp()   // 跟 Claude 紀錄同欄位：md 和交接看得到時間
        if var msg = obj["message"] as? [String: Any], var blocks = msg["content"] as? [[String: Any]] {
            for i in blocks.indices {
                if blocks[i]["type"] as? String == "tool_result", let c = blocks[i]["content"] as? String, c.count > 20_000 {
                    blocks[i]["content"] = String(c.prefix(20_000)) + "\n…（紀錄只存前 2 萬字）"
                }
            }
            msg["content"] = blocks
            obj["message"] = msg
        }
        guard let d = Transcripts.redactedJSON(obj) else { return }
        Transcripts.append(d + Data([0x0a]), to: transcriptURL)      // 寫不進去會記進事件紀錄（Transcripts.append）
    }
}

/// 讀 server-sent events（一行一個「data: {…}」）；事件、結束都回主執行緒
final class SSE: NSObject, URLSessionDataDelegate {
    private var buffer = Data()
    private var session: URLSession!
    private var task: URLSessionDataTask?
    private let onEvent: ([String: Any]) -> Void
    private let onDone: (String?) -> Void
    private var status = 0
    private var body = Data()   // 不是 200 時的錯誤內容
    private var receivedDone = false
    private var receivedFinishReason = false
    private let rejectRedirects: Bool

    /// 實際送出 SSE 用的 URLSessionConfiguration。
    /// 外部模型（`noProxyAndNoRedirect == true`）改走 `ExternalModelServer.makeStreamingURLSessionConfiguration()`；
    /// `timeout` 參數保留簽名相容，但外部串流不再用它當總時限（改用 180 秒閒置時限與 24 小時總時限）。
    static func makeSessionConfiguration(timeout: TimeInterval, noProxyAndNoRedirect: Bool) -> URLSessionConfiguration {
        noProxyAndNoRedirect
            ? ExternalModelServer.makeStreamingURLSessionConfiguration()
            : URLSessionConfiguration.ephemeral
    }

    init(_ request: URLRequest, noProxyAndNoRedirect: Bool = false, startImmediately: Bool = true, onEvent: @escaping ([String: Any]) -> Void, onDone: @escaping (String?) -> Void) {
        self.onEvent = onEvent
        self.onDone = onDone
        self.rejectRedirects = noProxyAndNoRedirect
        super.init()
        let config = Self.makeSessionConfiguration(timeout: request.timeoutInterval, noProxyAndNoRedirect: noProxyAndNoRedirect)
        session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        task = session.dataTask(with: request)
        if startImmediately {
            task?.resume()
        }
    }

    var sessionForTest: URLSession { session }
    var taskForTest: URLSessionDataTask? { task }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(rejectRedirects ? nil : request)
    }

    func cancel() { task?.cancel(); session.invalidateAndCancel() }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        completionHandler(.allow)
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard status == 200 else { body.append(data); return }
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0a) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            consume(line)
        }
    }

    private func consume(_ rawLine: Data) {
        var line = rawLine
        if line.last == 0x0d { line.removeLast() }
        guard line.starts(with: Data("data: ".utf8)) else { return }
        let payload = line.dropFirst(6)
        if payload.starts(with: Data("[DONE]".utf8)) { receivedDone = true; return }
        guard let o = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else { return }
        if let choices = o["choices"] as? [[String: Any]],
           choices.contains(where: { $0["finish_reason"] is String }) {
            receivedFinishReason = true
        }
        onEvent(o)
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        if status == 200, !buffer.isEmpty {
            // SSE 最後一行可能沒有換行；關閉連線時仍要解析完整的 data frame。
            consume(buffer)
            buffer.removeAll()
        }
        if let e = error as? URLError, e.code == .cancelled { return }
        if let error {
            if receivedFinishReason { onDone(nil); return }
            if let e = error as? URLError { onDone("URLError \(e.errorCode)：\(e.localizedDescription)") }
            else { onDone(error.localizedDescription) }
            return
        }
        if status != 200 { onDone(L("伺服器回 \(status)：") + String(decoding: body.prefix(300), as: UTF8.self)); return }
        guard receivedDone || receivedFinishReason else { onDone(L("串流中途斷掉")); return }
        onDone(nil)
    }
}
