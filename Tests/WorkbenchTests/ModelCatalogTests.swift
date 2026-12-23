import XCTest
@testable import Workbench

final class ModelCatalogTests: XCTestCase {
    private var suites: [String] = []
    private var tempDirs: [URL] = []
    private var originalSharedCatalog: ModelCatalog?

    override func setUp() {
        super.setUp()
        originalSharedCatalog = ModelCatalog.shared
    }

    override func tearDown() {
        if let original = originalSharedCatalog {
            ModelCatalog.shared = original
            originalSharedCatalog = nil
        }
        for suite in suites {
            removeTestSuiteFile(suite)
        }
        suites.removeAll()
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeDefaults(_ tag: String = "model-catalog") throws -> UserDefaults {
        let suite = temporaryTestSuiteName(tag)
        suites.append(suite)
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func makeTempDir(_ prefix: String = "model-catalog-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeScript(in dir: URL, name: String, body: String) throws -> String {
        let url = dir.appendingPathComponent(name)
        try body.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url.path
    }

    // MARK: - ① 假 codex 輸出 hide／list 混合：只列 list，強度與預設取自輸出

    func testCodexParsingAndCatalogFiltersListOnlyAndUsesOutputLevels() throws {
        let defaults = try makeDefaults("codex-list-hide")
        let fakeCodexJSON = #"""
        {
          "models": [
            {
              "slug": "gpt-5.6-luna",
              "display_name": "GPT-5.6 Luna",
              "visibility": "list",
              "priority": 20,
              "default_reasoning_level": "medium",
              "supported_reasoning_levels": [
                {"effort": "low"},
                {"effort": "medium"},
                {"effort": "high"}
              ]
            },
            {
              "slug": "gpt-6-hidden-exp",
              "display_name": "GPT-6 Hidden Exp",
              "visibility": "hide",
              "priority": 5,
              "default_reasoning_level": "high",
              "supported_reasoning_levels": [
                {"effort": "low"},
                {"effort": "high"},
                {"effort": "ultra"}
              ]
            },
            {
              "slug": "gpt-6-luna",
              "display_name": "GPT-6 Luna",
              "visibility": "list",
              "priority": 10,
              "default_reasoning_level": "xhigh",
              "supported_reasoning_levels": [
                {"effort": "low"},
                {"effort": "medium"},
                {"effort": "high"},
                {"effort": "xhigh"}
              ]
            }
          ]
        }
        """#

        let catalog = ModelCatalog(
            defaults: defaults,
            runner: { exe, args, _ in
                if exe == "/fake/codex", args == ["debug", "models"] {
                    return .success(fakeCodexJSON)
                }
                return .notInstalled
            },
            codexExecutable: { "/fake/codex" },
            agyExecutable: { nil },
            log: { _, _ in },
            notify: {}
        )

        catalog.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_000_000))

        XCTAssertEqual(catalog.source(for: .codex), .cli)
        XCTAssertEqual(catalog.codexModels.map(\.id), ["gpt-6-luna", "gpt-5.6-luna"], "只列 visibility==list 且依 priority 升冪排序")
        XCTAssertEqual(catalog.codexHiddenModels.map(\.id), ["gpt-6-hidden-exp"])
        XCTAssertEqual(catalog.codexLevels(for: "gpt-6-luna"), ["low", "medium", "high", "xhigh"])
        XCTAssertEqual(catalog.codexDefaultLevel(for: "gpt-6-luna"), "xhigh")
        XCTAssertEqual(catalog.codexLevels(for: "gpt-5.6-luna"), ["low", "medium", "high"])
        XCTAssertEqual(catalog.codexDefaultLevel(for: "gpt-5.6-luna"), "medium")
    }

    // MARK: - ② 假 agy 輸出含新 id、Orchestrator、Fetching 行與固定型

    func testAgyParsingMergesBaseOrdersLevelsExcludesOrchestratorAndResolvesSendID() throws {
        let defaults = try makeDefaults("agy-parse")
        let fakeAgyOutput = [
            "Fetching available models...",
            "gemini-3.8-flash-high\tGemini 3.8 Flash (High)",
            "gemini-3.8-flash-low\tGemini 3.8 Flash (Low)",
            "gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)",
            "gemini-4-neon-medium\tGemini 4 Neon (Medium)",
            "gemini-4-neon-low\tGemini 4 Neon (Low)",
            "gemini-4-neon-high\tGemini 4 Neon (High)",
            "gemini-pro-orchestrator-neon\tOrchestrator (Neon)",
            "gemini-pro-orchestrator-carbon\tOrchestrator (Carbon)",
            "gemini-pro-orchestrator-argon\tOrchestrator (Argon)",
            "gpt-oss-120b-medium\tGPT-OSS 120B (Medium)",
        ].joined(separator: "\n")

        let catalog = ModelCatalog(
            defaults: defaults,
            runner: { exe, args, _ in
                if exe == "/fake/agy", args == ["models"] {
                    return .success(fakeAgyOutput)
                }
                return .notInstalled
            },
            codexExecutable: { nil },
            agyExecutable: { "/fake/agy" },
            log: { _, _ in },
            notify: {}
        )

        catalog.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_000_000))
        ModelCatalog.shared = catalog

        XCTAssertEqual(catalog.source(for: .agy), .cli)
        let ids = catalog.agyModels.map(\.id)
        XCTAssertEqual(ids, ["gemini-4-neon-high", "gemini-3.8-flash-high", "gpt-oss-120b-medium"], "新款在前舊款在後且排除 Orchestrator")
        XCTAssertEqual(AgyBridge.name("gemini-4-neon-medium"), "Gemini 4 Neon")
        XCTAssertEqual(AgyBridge.levels(for: "gemini-4-neon-medium"), ["low", "medium", "high", "xhigh"], "強度固定排為 low→medium→high→xhigh")
        XCTAssertEqual(AgyBridge.levels(for: "gpt-oss-120b-medium"), [], "固定型模型不提供強度拉桿")
        XCTAssertTrue(AgyBridge.allowedModelIDs.contains("gemini-4-neon-medium"))
        XCTAssertTrue(AgyBridge.allowedModelIDs.contains("gemini-4-neon-xhigh"))
        XCTAssertFalse(AgyBridge.allowedModelIDs.contains("gemini-pro-orchestrator-neon"))

        // 通用尾碼拆解與 resolve（經由 ModelCatalog.shared）
        XCTAssertEqual(AgyBridge.level("gemini-4-neon-xhigh"), "xhigh")
        XCTAssertEqual(AgyBridge.base("gemini-4-neon-xhigh"), "gemini-4-neon")
        XCTAssertNil(AgyBridge.level("gpt-oss-120b-medium"))
        XCTAssertEqual(AgyBridge.resolve("gemini-4-neon-high", effort: "xhigh"), "gemini-4-neon-xhigh")
        XCTAssertEqual(AgyBridge.resolve("gemini-4-neon-high", effort: "medium"), "gemini-4-neon-medium")
        XCTAssertEqual(AgyBridge.resolve("gpt-oss-120b-medium", effort: "high"), "gpt-oss-120b-medium")
        XCTAssertEqual(ModelCatalog.stripAgyEffortSuffix("Orchestrator (Neon)"), "Orchestrator (Neon)", "非強度括號不可去除")

        // 送出時組出的 --model 參數為帶尾碼完整 id
        let resolvedModel = AgyBridge.resolve("gemini-4-neon-high", effort: "medium")
        let launchArgs = AgyBridge.arguments(model: resolvedModel, mode: nil, conversation: nil)
        let modelFlagIdx = try XCTUnwrap(launchArgs.firstIndex(of: "--model"))
        XCTAssertEqual(launchArgs[modelFlagIdx + 1], "gemini-4-neon-medium")
    }

    // MARK: - ③ 失敗／逾時／空輸出回退順序：快取 → 內建，並寫 EventLog

    func testFallbackOrderCLIToCacheToBuiltinAndLogsEvent() throws {
        let defaults = try makeDefaults("fallback-order")
        var logs: [(String, String)] = []

        // 無快取時：逾時 → 回退內建
        let noCacheTimeout = ModelCatalog(
            defaults: defaults,
            runner: { _, _, _ in .timedOut },
            codexExecutable: { "/fake/codex" },
            agyExecutable: { "/fake/agy" },
            log: { logs.append(($0, $1)) },
            notify: {}
        )
        noCacheTimeout.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(noCacheTimeout.source(for: .codex), .builtin)
        XCTAssertEqual(noCacheTimeout.source(for: .agy), .builtin)
        XCTAssertEqual(noCacheTimeout.codexModels.map(\.id), CodexBridge.builtinModels.map(\.id))
        XCTAssertEqual(noCacheTimeout.agyModels.map(\.id), AgyBridge.builtinModels.map(\.id))
        XCTAssertTrue(logs.contains { $0.0 == "模型清單" && $0.1.contains("回退至內建") })

        // 成功寫入快取
        let codexJSON = #"{"models":[{"slug":"gpt-6-luna","display_name":"GPT-6 Luna","visibility":"list","default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"}]}]}"#
        let agyText = "gemini-4-neon-medium\tGemini 4 Neon (Medium)\n"
        let seed = ModelCatalog(
            defaults: defaults,
            runner: { exe, _, _ in exe.contains("codex") ? .success(codexJSON) : .success(agyText) },
            codexExecutable: { "/fake/codex" },
            agyExecutable: { "/fake/agy" },
            log: { _, _ in },
            notify: {}
        )
        seed.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_001_000))
        XCTAssertEqual(seed.source(for: .codex), .cli)
        XCTAssertEqual(seed.source(for: .agy), .cli)

        // 有快取時：失敗／逾時／空輸出 → 一律回退快取
        for failureResult in [ModelCatalogCLIResult.failed(exitCode: 1, detail: "boom"), .timedOut, .success("   \n")] {
            logs.removeAll()
            let reloaded = ModelCatalog(
                defaults: defaults,
                runner: { _, _, _ in failureResult },
                codexExecutable: { "/fake/codex" },
                agyExecutable: { "/fake/agy" },
                log: { logs.append(($0, $1)) },
                notify: {}
            )
            reloaded.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_002_000))
            XCTAssertEqual(reloaded.source(for: .codex), .cache)
            XCTAssertEqual(reloaded.source(for: .agy), .cache)
            XCTAssertEqual(reloaded.codexModels.map(\.id), ["gpt-6-luna"])
            XCTAssertEqual(reloaded.agyModels.map(\.id), ["gemini-4-neon-medium"])
            XCTAssertTrue(logs.contains { $0.0 == "模型清單" && $0.1.contains("回退至快取") })
        }

        // 快取檔損毀 → 當作無快取、回退內建
        defaults.set(Data("not-valid-json".utf8), forKey: ModelCatalog.Engine.codex.defaultsKey)
        logs.removeAll()
        let corrupted = ModelCatalog(
            defaults: defaults,
            runner: { _, _, _ in .failed(exitCode: 1, detail: "err") },
            codexExecutable: { "/fake/codex" },
            agyExecutable: { nil },
            log: { logs.append(($0, $1)) },
            notify: {}
        )
        corrupted.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_003_000))
        XCTAssertEqual(corrupted.source(for: .codex), .builtin)
        XCTAssertTrue(logs.contains { $0.1.contains("快取損毀") })
    }

    // MARK: - ④ 已選模型不在新清單：標「已下架」、保留最後一次強度表、不自動改 model

    func testDeprecatedModelKeepsModelIDAndLastKnownLevels() throws {
        let defaults = try makeDefaults("deprecated-model")
        let initialCodex = #"""
        {"models":[
          {"slug":"gpt-6-astra","display_name":"GPT-6 Astra","visibility":"list","default_reasoning_level":"low","supported_reasoning_levels":[{"effort":"low"},{"effort":"high"},{"effort":"ultra"}]},
          {"slug":"gpt-6-luna","display_name":"GPT-6 Luna","visibility":"list","default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"}]}
        ]}
        """#
        let initialAgy = [
            "gemini-3.8-flash-low\tGemini 3.8 Flash (Low)",
            "gemini-3.8-flash-high\tGemini 3.8 Flash (High)",
            "gemini-4-neon-high\tGemini 4 Neon (High)",
            "gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)",
        ].joined(separator: "\n")

        let nextCodex = #"""
        {"models":[
          {"slug":"gpt-6-luna","display_name":"GPT-6 Luna","visibility":"list","default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"}]}
        ]}
        """#
        let nextAgy = [
            "gemini-4-neon-high\tGemini 4 Neon (High)",
            "gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)",
        ].joined(separator: "\n")

        var phase = 1
        let catalog = ModelCatalog(
            defaults: defaults,
            runner: { exe, _, _ in
                if exe.contains("codex") { return .success(phase == 1 ? initialCodex : nextCodex) }
                return .success(phase == 1 ? initialAgy : nextAgy)
            },
            codexExecutable: { "/fake/codex" },
            agyExecutable: { "/fake/agy" },
            log: { _, _ in },
            notify: {}
        )
        ModelCatalog.shared = catalog

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        catalog.refreshSync(isLaunch: true, now: t0)
        XCTAssertFalse(CodexBridge.isDeprecated("gpt-6-astra"))
        XCTAssertFalse(AgyBridge.isDeprecated("gemini-3.8-flash-high"))

        // 清單更新：gpt-6-astra 與 gemini-3.8-flash 下架
        phase = 2
        catalog.refreshSync(isLaunch: false, force: true, now: t0.addingTimeInterval(60))

        // 經由 CodexBridge／AgyBridge（走 ModelCatalog.shared）驗證已下架標記與保留的強度表
        XCTAssertTrue(CodexBridge.isDeprecated("gpt-6-astra"))
        XCTAssertFalse(CodexBridge.isDeprecated("gpt-6-luna"))
        XCTAssertEqual(CodexBridge.levels(for: "gpt-6-astra"), ["low", "high", "ultra"])
        XCTAssertTrue(CodexBridge.levels(for: "gpt-6-astra").contains("ultra"))
        XCTAssertEqual(CodexBridge.defaultLevel(for: "gpt-6-astra"), "low")
        XCTAssertEqual(CodexBridge.name("gpt-6-astra"), "GPT-6 Astra")

        XCTAssertTrue(AgyBridge.isDeprecated("gemini-3.8-flash-high"))
        XCTAssertFalse(AgyBridge.isDeprecated("gemini-4-neon-high"))
        XCTAssertEqual(AgyBridge.levels(for: "gemini-3.8-flash-high"), ["low", "high"])
        XCTAssertEqual(AgyBridge.name("gemini-3.8-flash-high"), "Gemini 3.8 Flash")
        XCTAssertEqual(AgyBridge.resolve("gemini-3.8-flash-high", effort: "low"), "gemini-3.8-flash-low")
        XCTAssertEqual(AgyBridge.resolve("gemini-4-neon-high", effort: "xhigh"), "gemini-4-neon-xhigh")
    }

    // MARK: - ⑤ 24 小時節流：未滿不重跑、啟動必跑、強制重測必跑

    func testTwentyFourHourThrottleAndLaunchAlwaysRefreshes() throws {
        let defaults = try makeDefaults("throttle-24h")
        var codexCalls = 0
        let codexJSON = #"{"models":[{"slug":"gpt-6-luna","display_name":"GPT-6 Luna","visibility":"list","default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"medium"}]}]}"#

        let catalog = ModelCatalog(
            defaults: defaults,
            runner: { exe, _, _ in
                if exe.contains("codex") {
                    codexCalls += 1
                    return .success(codexJSON)
                }
                return .notInstalled
            },
            codexExecutable: { "/fake/codex" },
            agyExecutable: { nil },
            log: { _, _ in },
            notify: {}
        )

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        catalog.refreshSync(isLaunch: true, now: t0)
        XCTAssertEqual(codexCalls, 1)

        // 23 小時後非啟動、非強制 → 節流不重跑
        catalog.refreshSync(isLaunch: false, force: false, now: t0.addingTimeInterval(23 * 3600))
        XCTAssertEqual(codexCalls, 1)

        // 即使未滿 24 小時，模擬啟動（isLaunch: true）→ 必跑
        let tLaunch = t0.addingTimeInterval(23 * 3600)
        catalog.refreshSync(isLaunch: true, force: false, now: tLaunch)
        XCTAssertEqual(codexCalls, 2)

        // 距離上次成功滿 24 小時 → 自動重跑
        let tAfter24h = tLaunch.addingTimeInterval(24 * 3600)
        catalog.refreshSync(isLaunch: false, force: false, now: tAfter24h)
        XCTAssertEqual(codexCalls, 3)

        // 剛跑完 10 秒後按「重新偵測」（force: true）→ 必跑
        catalog.refreshSync(isLaunch: false, force: true, now: tAfter24h.addingTimeInterval(10))
        XCTAssertEqual(codexCalls, 4)
    }

    func testStartTriggersInitialBackgroundRefreshEvenWithRecentCache() throws {
        let defaults = try makeDefaults("start-always-runs")
        let codexJSON = #"{"models":[{"slug":"gpt-6-luna","display_name":"GPT-6 Luna","visibility":"list","default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"medium"}]}]}"#

        // 先寫入 1 分鐘前剛更新過的快取，確認 start() 仍因啟動必跑而呼叫一次 runner
        let seed = ModelCatalog(
            defaults: defaults,
            runner: { exe, _, _ in exe.contains("codex") ? .success(codexJSON) : .notInstalled },
            codexExecutable: { "/fake/codex" },
            agyExecutable: { nil },
            log: { _, _ in },
            notify: {}
        )
        seed.refreshSync(isLaunch: true, now: Date().addingTimeInterval(-60))

        let countLock = NSLock()
        var startCalls = 0
        let ranExpectation = expectation(description: "start() triggers initial background refresh")
        let catalog = ModelCatalog(
            defaults: defaults,
            runner: { exe, _, _ in
                if exe.contains("codex") {
                    countLock.lock()
                    startCalls += 1
                    let current = startCalls
                    countLock.unlock()
                    if current == 1 {
                        ranExpectation.fulfill()
                    }
                    return .success(codexJSON)
                }
                return .notInstalled
            },
            codexExecutable: { "/fake/codex" },
            agyExecutable: { nil },
            log: { _, _ in },
            notify: {}
        )

        catalog.start()
        wait(for: [ranExpectation], timeout: 5)
        countLock.lock()
        let finalCalls = startCalls
        countLock.unlock()
        XCTAssertEqual(finalCalls, 1)
    }

    // MARK: - ⑥ 空清單不覆寫快取

    func testEmptyModelListDoesNotOverwriteCache() throws {
        let defaults = try makeDefaults("empty-no-overwrite")
        let validCodex = #"{"models":[{"slug":"gpt-6-luna","display_name":"GPT-6 Luna","visibility":"list","default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"medium"}]}]}"#
        let validAgy = "gemini-4-neon-high\tGemini 4 Neon (High)\n"

        var codexResult: ModelCatalogCLIResult = .success(validCodex)
        var agyResult: ModelCatalogCLIResult = .success(validAgy)
        var logs: [(String, String)] = []

        let catalog = ModelCatalog(
            defaults: defaults,
            runner: { exe, _, _ in
                exe.contains("codex") ? codexResult : agyResult
            },
            codexExecutable: { "/fake/codex" },
            agyExecutable: { "/fake/agy" },
            log: { logs.append(($0, $1)) },
            notify: {}
        )

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        catalog.refreshSync(isLaunch: true, now: t0)
        XCTAssertEqual(catalog.codexModels.map(\.id), ["gpt-6-luna"])
        XCTAssertEqual(catalog.agyModels.map(\.id), ["gemini-4-neon-high"])

        let savedCodexData = try XCTUnwrap(defaults.data(forKey: ModelCatalog.Engine.codex.defaultsKey))
        let savedAgyData = try XCTUnwrap(defaults.data(forKey: ModelCatalog.Engine.agy.defaultsKey))

        // Codex 回傳 0 筆 list（只有 hide）與 agy 回傳過濾後 0 筆 → 視同失敗，不覆寫快取
        codexResult = .success(#"{"models":[{"slug":"only-hidden","display_name":"Hidden","visibility":"hide"}]}"#)
        agyResult = .success("Fetching available models...\ngemini-pro-orchestrator-neon\tOrchestrator (Neon)\n")
        logs.removeAll()
        catalog.refreshSync(isLaunch: false, force: true, now: t0.addingTimeInterval(60))

        XCTAssertEqual(catalog.source(for: .codex), .cache)
        XCTAssertEqual(catalog.source(for: .agy), .cache)
        XCTAssertEqual(catalog.codexModels.map(\.id), ["gpt-6-luna"])
        XCTAssertEqual(catalog.agyModels.map(\.id), ["gemini-4-neon-high"])
        XCTAssertEqual(defaults.data(forKey: ModelCatalog.Engine.codex.defaultsKey), savedCodexData, "空清單不可覆寫 codex 快取位元組")
        XCTAssertEqual(defaults.data(forKey: ModelCatalog.Engine.agy.defaultsKey), savedAgyData, "空清單不可覆寫 agy 快取位元組")
        XCTAssertTrue(logs.contains { $0.1.contains("回退至快取") })

        // CLI 失敗後，defaults 裡快取位元組亦須逐位元相同
        codexResult = .failed(exitCode: 1, detail: "cli error")
        agyResult = .timedOut
        catalog.refreshSync(isLaunch: false, force: true, now: t0.addingTimeInterval(120))

        XCTAssertEqual(catalog.source(for: .codex), .cache)
        XCTAssertEqual(catalog.source(for: .agy), .cache)
        XCTAssertEqual(defaults.data(forKey: ModelCatalog.Engine.codex.defaultsKey), savedCodexData, "失敗不可覆寫 codex 快取位元組")
        XCTAssertEqual(defaults.data(forKey: ModelCatalog.Engine.agy.defaultsKey), savedAgyData, "失敗不可覆寫 agy 快取位元組")
    }

    // MARK: - 垃圾行格式過濾與 Codex 缺少 supported_reasoning_levels 退回內建

    func testAgyGarbageTabLinesAreIgnoredAndAllGarbagePreservesCache() throws {
        let defaults = try makeDefaults("agy-garbage-lines")
        let mixedAgy = [
            "Fetching available models...",
            "Error:\tsomething went wrong",
            "UPPER_INVALID\tBad Case",
            "-bad-leading-dash\tBad Dash",
            "gemini-4-neon-high\tGemini 4 Neon (High)",
            "gemini-4-neon-medium\tGemini 4 Neon (Medium)",
        ].joined(separator: "\n")
        let allGarbageAgy = [
            "Fetching available models...",
            "Error:\tsomething",
            "Warning:\tnot a model",
            "INVALID ID\tStill Invalid",
        ].joined(separator: "\n")

        var agyPayload = mixedAgy
        let catalog = ModelCatalog(
            defaults: defaults,
            runner: { exe, _, _ in
                if exe.contains("agy") { return .success(agyPayload) }
                return .notInstalled
            },
            codexExecutable: { nil },
            agyExecutable: { "/fake/agy" },
            log: { _, _ in },
            notify: {}
        )

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        catalog.refreshSync(isLaunch: true, now: t0)
        XCTAssertEqual(catalog.source(for: .agy), .cli)
        XCTAssertEqual(catalog.agyModels.map(\.id), ["gemini-4-neon-high"])
        XCTAssertEqual(catalog.agyLevels(for: "gemini-4-neon-high"), ["medium", "high"])
        let savedAgyData = try XCTUnwrap(defaults.data(forKey: ModelCatalog.Engine.agy.defaultsKey))

        // 全是垃圾行 → 視同空清單＝失敗，回退快取且不覆寫
        agyPayload = allGarbageAgy
        catalog.refreshSync(isLaunch: false, force: true, now: t0.addingTimeInterval(60))
        XCTAssertEqual(catalog.source(for: .agy), .cache)
        XCTAssertEqual(catalog.agyModels.map(\.id), ["gemini-4-neon-high"])
        XCTAssertEqual(defaults.data(forKey: ModelCatalog.Engine.agy.defaultsKey), savedAgyData)

        // Codex slug 同樣套用格式檢查：非法 slug 略過，全非法回傳 nil
        let badCodex = #"{"models":[{"slug":"Error: bad","display_name":"Bad","visibility":"list"},{"slug":"UPPER","display_name":"Upper","visibility":"list"}]}"#
        XCTAssertNil(ModelCatalog.parseCodexModels(badCodex))
    }

    func testCodexMissingSupportedReasoningLevelsFallsBackToBuiltinNonEmpty() throws {
        let defaults = try makeDefaults("codex-missing-levels")
        let codexMissingLevels = #"""
        {"models":[
          {"slug":"gpt-6-astra","display_name":"GPT-6 Astra","visibility":"list"},
          {"slug":"gpt-7-new","display_name":"GPT-7 New","visibility":"list","supported_reasoning_levels":[]}
        ]}
        """#
        let nextCodex = #"""
        {"models":[
          {"slug":"gpt-6-luna","display_name":"GPT-6 Luna","visibility":"list","default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"low"},{"effort":"medium"}]}
        ]}
        """#

        var phase = 1
        let catalog = ModelCatalog(
            defaults: defaults,
            runner: { exe, _, _ in
                if exe.contains("codex") { return .success(phase == 1 ? codexMissingLevels : nextCodex) }
                return .notInstalled
            },
            codexExecutable: { "/fake/codex" },
            agyExecutable: { nil },
            log: { _, _ in },
            notify: {}
        )
        ModelCatalog.shared = catalog

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        catalog.refreshSync(isLaunch: true, now: t0)

        let astraLevels = CodexBridge.levels(for: "gpt-6-astra")
        XCTAssertFalse(astraLevels.isEmpty)
        XCTAssertEqual(astraLevels, CodexBridge.builtinLevels(for: "gpt-6-astra"))
        XCTAssertTrue(astraLevels.contains("ultra"))
        XCTAssertEqual(CodexBridge.defaultLevel(for: "gpt-6-astra"), CodexBridge.builtinDefaultLevel(for: "gpt-6-astra"))

        let newLevels = CodexBridge.levels(for: "gpt-7-new")
        XCTAssertEqual(newLevels, [], "明確回傳 supported_reasoning_levels: [] 代表固定型模型，不可補 builtinLevels")
        XCTAssertNil(catalog.codexModels.first(where: { $0.id == "gpt-7-new" })?.defaultLevel)

        // 下架後缺漏 key 的模型仍保留非空強度表，固定型模型維持空陣列
        phase = 2
        catalog.refreshSync(isLaunch: false, force: true, now: t0.addingTimeInterval(60))
        XCTAssertTrue(CodexBridge.isDeprecated("gpt-6-astra"))
        XCTAssertEqual(CodexBridge.levels(for: "gpt-6-astra"), CodexBridge.builtinLevels(for: "gpt-6-astra"))
        XCTAssertEqual(CodexBridge.levels(for: "gpt-7-new"), [])
    }

    // MARK: - 預設模型不在清單時改取清單第一項並寫 EventLog

    func testDefaultModelFallsBackToFirstItemAndLogs() throws {
        let defaults = try makeDefaults("default-fallback")
        let codexJSON = #"{"models":[{"slug":"gpt-5.6-luna","display_name":"GPT-5.6 Luna","visibility":"list","priority":1,"default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"medium"}]}]}"#
        let agyText = "gemini-4-neon-high\tGemini 4 Neon (High)\n"
        var logs: [(String, String)] = []

        let catalog = ModelCatalog(
            defaults: defaults,
            runner: { exe, _, _ in .success(exe.contains("codex") ? codexJSON : agyText) },
            codexExecutable: { "/fake/codex" },
            agyExecutable: { "/fake/agy" },
            log: { logs.append(($0, $1)) },
            notify: {}
        )
        catalog.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_000_000))

        XCTAssertEqual(catalog.resolvedDefaultModelID(for: .codex, preferred: "gpt-6-luna"), "gpt-5.6-luna")
        XCTAssertEqual(catalog.resolvedDefaultModelID(for: .agy, preferred: "gemini-4-hydrogen-high"), "gemini-4-neon-high")
        XCTAssertTrue(logs.contains { $0.1.contains("codex 預設模型 gpt-6-luna 不在清單，改用 gpt-5.6-luna") })
        XCTAssertTrue(logs.contains { $0.1.contains("agy 預設模型 gemini-4-hydrogen-high 不在清單，改用 gemini-4-neon-high") })
    }

    // MARK: - 真實執行暫存假 CLI 腳本與逾時保護

    func testDefaultCLIRunnerExecutesTempScriptAndHandlesTimeout() throws {
        let dir = try makeTempDir("cli-runner")
        let okScript = try makeScript(in: dir, name: "fake-agy.sh", body: """
        #!/bin/sh
        printf 'Fetching available models...\\n'
        printf 'gemini-4-neon-medium\\tGemini 4 Neon (Medium)\\n'
        """)
        let slowScript = try makeScript(in: dir, name: "slow-cli.sh", body: """
        #!/bin/sh
        sleep 5
        """)

        let ok = ModelCatalog.defaultCLIRunner(executable: okScript, arguments: ["models"], timeout: 5)
        switch ok {
        case .success(let output):
            let parsed = ModelCatalog.parseAgyModels(output)
            XCTAssertEqual(parsed?.map(\.id), ["gemini-4-neon-medium"])
        default:
            XCTFail("預期假腳本成功，實際為 \(ok)")
        }

        let timedOut = ModelCatalog.defaultCLIRunner(executable: slowScript, arguments: [], timeout: 0.3)
        XCTAssertEqual(timedOut, .timedOut)
    }

    // MARK: - 舊磁碟快取回退時重新套用目前 agy 預設強度規則

    func testLegacyAgyCacheNormalizesDefaultRepresentativeToHighOnTimeout() throws {
        let defaults = try makeDefaults("legacy-agy-cache-high")
        let legacySnapshot = ModelCatalogSnapshot(
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_000),
            models: [
                CatalogModel(
                    id: "gemini-4-neon-xhigh",
                    name: "Gemini 4 Neon",
                    levels: ["low", "medium", "high", "xhigh"],
                    defaultLevel: "xhigh",
                    visibility: nil,
                    priority: nil,
                    allIDs: [
                        "gemini-4-neon-low",
                        "gemini-4-neon-medium",
                        "gemini-4-neon-high",
                        "gemini-4-neon-xhigh",
                    ]
                ),
                CatalogModel(
                    id: "gemini-4-beta-xhigh",
                    name: "Gemini 4 Beta",
                    levels: ["medium", "xhigh"],
                    defaultLevel: "xhigh",
                    visibility: nil,
                    priority: nil,
                    allIDs: ["gemini-4-beta-medium", "gemini-4-beta-xhigh"]
                ),
                CatalogModel(
                    id: "gpt-oss-120b-medium",
                    name: "GPT-OSS 120B",
                    levels: [],
                    defaultLevel: nil,
                    visibility: nil,
                    priority: nil,
                    allIDs: ["gpt-oss-120b-medium"]
                ),
            ],
            hiddenModels: [],
            knownLevels: [
                "gemini-4-neon": ["low", "medium", "high", "xhigh"],
                "gemini-4-beta": ["medium", "xhigh"],
                "gpt-oss-120b-medium": [],
            ],
            knownDefaultLevels: [
                "gemini-4-neon": "xhigh",
                "gemini-4-beta": "xhigh",
            ],
            knownNames: [
                "gemini-4-neon": "Gemini 4 Neon",
                "gemini-4-beta": "Gemini 4 Beta",
                "gpt-oss-120b-medium": "GPT-OSS 120B",
            ]
        )
        let rawData = try JSONEncoder().encode(legacySnapshot)
        defaults.set(rawData, forKey: ModelCatalog.Engine.agy.defaultsKey)

        // 尚未觸發 refreshSync（剛讀舊快取）即應套用目前的預設挑選規則
        let coldLoaded = ModelCatalog(
            defaults: defaults,
            runner: { _, _, _ in .timedOut },
            codexExecutable: { nil },
            agyExecutable: { "/fake/agy" },
            log: { _, _ in },
            notify: {}
        )
        XCTAssertEqual(coldLoaded.source(for: .agy), .cache)
        XCTAssertEqual(
            coldLoaded.agyModels.map(\.id),
            ["gemini-4-neon-high", "gemini-4-beta-medium", "gpt-oss-120b-medium"]
        )

        // 升級後啟動時 `agy models` 逾時：沿用舊磁碟快取但新聊天室預設落在 high
        let catalog = ModelCatalog(
            defaults: defaults,
            runner: { _, _, _ in .timedOut },
            codexExecutable: { nil },
            agyExecutable: { "/fake/agy" },
            log: { _, _ in },
            notify: {}
        )
        catalog.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_003_600))
        ModelCatalog.shared = catalog

        XCTAssertEqual(catalog.source(for: .agy), .cache)
        let neon = try XCTUnwrap(catalog.agyModels.first { AgyBridge.base($0.id) == "gemini-4-neon" })
        XCTAssertEqual(neon.id, "gemini-4-neon-high", "讀舊快取時 Neon 代表 id 應正規化為 high")
        XCTAssertEqual(neon.defaultLevel, "high")
        XCTAssertEqual(neon.levels, ["low", "medium", "high", "xhigh"])
        XCTAssertEqual(AgyBridge.models.first(where: { AgyBridge.base($0.id) == "gemini-4-neon" })?.id, "gemini-4-neon-high")
        XCTAssertEqual(AgyBridge.level(neon.id), "high")

        // 沒 high 有 medium 的模型應退回 medium；固定型模型維持不變
        let beta = try XCTUnwrap(catalog.agyModels.first { AgyBridge.base($0.id) == "gemini-4-beta" })
        XCTAssertEqual(beta.id, "gemini-4-beta-medium")
        XCTAssertEqual(beta.defaultLevel, "medium")
        let fixed = try XCTUnwrap(catalog.agyModels.first { $0.id == "gpt-oss-120b-medium" })
        XCTAssertEqual(fixed.levels, [])
        XCTAssertNil(fixed.defaultLevel)

        // 使用者手動選 xhigh 與既有聊天室存檔（xhigh）均不變、不被判已下架
        XCTAssertTrue(AgyBridge.allowedModelIDs.contains("gemini-4-neon-xhigh"))
        XCTAssertTrue(AgyBridge.allowedModelIDs.contains("gemini-4-neon-high"))
        XCTAssertEqual(AgyBridge.resolve("gemini-4-neon-high", effort: "xhigh"), "gemini-4-neon-xhigh")
        XCTAssertEqual(AgyBridge.level("gemini-4-neon-xhigh"), "xhigh")
        XCTAssertEqual(AgyBridge.resolve("gemini-4-neon-xhigh", effort: nil), "gemini-4-neon-xhigh")
        XCTAssertFalse(AgyBridge.isDeprecated("gemini-4-neon-xhigh"))

        // 若預設模型不在清單內，fallback 第一項同樣取正規化後的 high
        XCTAssertEqual(catalog.resolvedDefaultModelID(for: .agy, preferred: "gemini-4-hydrogen-high"), "gemini-4-neon-high")
    }

    /// 模型清單還沒抓到（剛裝好、離線）時，內建清單也要有這兩個，不然會退回清單第一個
    func testCommanderDefaultsAreInBuiltinLists() {
        XCTAssertTrue(CodexBridge.builtinLevels(for: CommanderEngineDefaults.codexModel).contains(CommanderEngineDefaults.codexEffort))
        XCTAssertEqual(CodexBridge.builtinModels.first?.id, CommanderEngineDefaults.codexModel)
        XCTAssertEqual(AgyBridge.builtinModels.first?.id, CommanderEngineDefaults.agyModel)
    }

    // MARK: - 12/22 第二輪審查 6 區第 7 條：new --engine 沒寫 --model

    func testCommanderCreateDefaultsFollowDispatchRules() throws {
        let codexJSON = #"{"models":[{"slug":"gpt-6-luna","display_name":"GPT-6 Luna","visibility":"list","priority":1,"default_reasoning_level":"medium","supported_reasoning_levels":[{"effort":"medium"}]},{"slug":"gpt-6.3-astra","display_name":"GPT-6.3 Astra","visibility":"list","priority":2,"default_reasoning_level":"high","supported_reasoning_levels":[{"effort":"low"},{"effort":"high"}]}]}"#
        let agyText = "gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\ngemini-4-neon-high\tGemini 4 Neon (High)\n"
        let catalog = ModelCatalog(
            defaults: try makeDefaults("commander-default"),
            runner: { exe, _, _ in .success(exe.contains("codex") ? codexJSON : agyText) },
            codexExecutable: { "/fake/codex" }, agyExecutable: { "/fake/agy" }, log: { _, _ in }, notify: {}
        )
        catalog.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_000_000))
        let catalogWas = ModelCatalog.shared
        ModelCatalog.shared = catalog
        defer { ModelCatalog.shared = catalogWas }
        let agyWas = Prefs.shared.agyEnabled
        Prefs.shared.agyEnabled = true
        defer { Prefs.shared.agyEnabled = agyWas }

        let dir = try makeTempDir("commander-default")
        let store = Store(directory: dir)
        let group = ConvGroup(name: "組"), project = Project(name: "p", path: dir.path, groupID: group.id)
        var chief = Conversation(projectID: project.id, title: "總指揮"); chief.groupID = group.id
        store.groups = [group]; store.projects = [project]; store.conversations = [chief]
        store.sessions = [SessionLayout(name: "組", windows: [], groups: [group.id], chief: chief.id)]
        func create(_ engine: String, model: String? = nil, effort: String? = nil) -> Conversation? {
            let r = store.commanderCreateEngine(caller: chief.id.uuidString, name: "新\(UUID().uuidString.prefix(4))", engine: engine, dir: dir.path, project: nil, model: model, effort: effort, mcp: nil, topic: nil)
            XCTAssertEqual(r.reply["ok"] as? Bool, true, "\(r.reply)")
            return r.conversation
        }
        XCTAssertEqual(create("agy")?.model, "agy:gemini-4-neon-high")
        try XCTSkipUnless(CodexBridge.installed, "這台沒裝 codex")
        let c = create("codex")
        XCTAssertEqual(c?.model, "codex:gpt-6.3-astra")
        XCTAssertEqual(c?.effort, "low")
        XCTAssertEqual(create("codex", effort: "high")?.effort, "high", "有寫的照寫的")
        XCTAssertNil(create("codex", model: "gpt-6.3-astra")?.effort, "有指定模型的照原本：強度跟模型清單的預設")
    }
}
