import Darwin
import XCTest
@testable import Workbench

final class ModelCatalogReviewFixesTests: XCTestCase {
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

    private func makeDefaults(_ tag: String) throws -> UserDefaults {
        let suite = temporaryTestSuiteName(tag)
        suites.append(suite)
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func makeTempDir(_ prefix: String = "model-catalog-review") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeExecutableScript(in dir: URL, name: String, body: String) throws -> String {
        let url = dir.appendingPathComponent(name)
        try body.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    private func cleanupResidualProcess(pidFile: URL) {
        guard let raw = try? String(contentsOf: pidFile, encoding: .utf8),
              let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 1,
              pid != getpid() else {
            return
        }
        if Darwin.kill(pid, 0) == 0 {
            _ = Darwin.kill(pid, SIGKILL)
        }
    }

    // MARK: - C1: parseAgyModels strict weak ordering ([4] vs [4, 0])

    func testC1_ParseAgyModelsStrictWeakOrderingPreservesCLIOrderForEqualVersions() throws {
        let neonLines = [
            "gemini-4-neon-medium\tGemini 4 Neon (Medium)",
            "gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)",
        ]
        let proLines = [
            "gemini-4.0-pro-high\tGemini 4.0 Pro (High)",
            "gemini-4.0-pro-low\tGemini 4.0 Pro (Low)",
        ]
        let carbonLines = [
            "gemini-4-carbon-high\tGemini 4 Carbon (High)",
            "gemini-4-carbon-medium\tGemini 4 Carbon (Medium)",
        ]
        let groups: [(base: String, lines: [String])] = [
            ("gemini-4-neon", neonLines),
            ("gemini-4.0-pro", proLines),
            ("gemini-4-carbon", carbonLines),
        ]
        let permutations: [[Int]] = [
            [0, 1, 2],
            [0, 2, 1],
            [1, 0, 2],
            [1, 2, 0],
            [2, 0, 1],
            [2, 1, 0],
        ]

        for perm in permutations {
            var lines: [String] = ["gemini-3.8-flash-high\tGemini 3.8 Flash (High)"]
            for idx in perm {
                lines.append(contentsOf: groups[idx].lines)
            }
            lines.append("gemini-5-alpha-high\tGemini 5 Alpha (High)")

            let parsed = try XCTUnwrap(ModelCatalog.parseAgyModels(lines.joined(separator: "\n")))
            let parsedBases = parsed.map { AgyBridge.base($0.id) }
            let expectedV4Order = perm.map { groups[$0].base }
            XCTAssertEqual(
                parsedBases,
                ["gemini-5-alpha"] + expectedV4Order + ["gemini-3.8-flash"],
                "排列 \(perm) 應穩定排序：版本高者在前，[4] 與 [4, 0] 等版本維持 CLI 出現順序"
            )
        }

        // 大量等版本（[4]、[4,0]、[4,0,0]）交替出現，確認排序器不會因違反 strict weak ordering 崩潰或亂序
        var manyLines: [String] = []
        var expectedManyBases: [String] = []
        for i in 0..<24 {
            let base: String
            switch i % 3 {
            case 0: base = "gemini-4-v\(i)"
            case 1: base = "gemini-4.0-v\(i)"
            default: base = "gemini-4.0.0-v\(i)"
            }
            expectedManyBases.append(base)
            manyLines.append("\(base)-high\tGemini \(i) (High)")
        }
        let parsedMany = try XCTUnwrap(ModelCatalog.parseAgyModels(manyLines.joined(separator: "\n")))
        XCTAssertEqual(parsedMany.map { AgyBridge.base($0.id) }, expectedManyBases)
    }

    // MARK: - C2: AgyBridge.builtinLevels & resolve without cache for Neon

    func testC2_AgyBridgeBuiltinLevelsAndResolveWithoutCacheSupportsNeonXhigh() throws {
        XCTAssertEqual(AgyBridge.builtinLevels(for: "gemini-4-neon-medium"), ["low", "medium", "high", "xhigh"])
        XCTAssertTrue(AgyBridge.builtinLevels(for: "gemini-4-neon-medium").contains("xhigh"))
        XCTAssertTrue(AgyBridge.builtinLevels(for: "gemini-4-hydrogen-high").contains("xhigh"))
        XCTAssertFalse(AgyBridge.builtinLevels(for: "gemini-4-carbon-high").contains("xhigh"))
        XCTAssertEqual(AgyBridge.builtinLevels(for: "gemini-4-carbon-high"), ["low", "medium", "high"])
        XCTAssertEqual(AgyBridge.builtinLevels(for: "gpt-oss-120b-medium"), [])

        // 無快取時 AgyBridge.resolve 走 builtinLevels，Neon 可切到 xhigh、Carbon 維持原模型
        let defaults = try makeDefaults("c2-no-cache")
        let emptyCatalog = ModelCatalog(
            defaults: defaults,
            runner: { _, _, _ in .notInstalled },
            codexExecutable: { nil },
            agyExecutable: { nil },
            log: { _, _ in },
            notify: {}
        )
        ModelCatalog.shared = emptyCatalog

        XCTAssertEqual(AgyBridge.resolve("gemini-4-neon-medium", effort: "xhigh"), "gemini-4-neon-xhigh")
        XCTAssertEqual(AgyBridge.resolve("gemini-4-carbon-high", effort: "xhigh"), "gemini-4-carbon-high")
    }

    // MARK: - C3: parseAgyModels rejects header/warning/error lines & strips 3rd+ tab columns

    func testC3_ParseAgyModelsFiltersGarbageIDsAndTakesOnlySecondColumn() throws {
        let mixedOutput = [
            "id\tname",
            "model\tdisplay_name",
            "name\tdescription",
            "  warning\taccount expiring soon",
            "error\tnot logged in",
            "gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)\tdefault",
            "gemini-4-neon-medium\tGemini 4 Neon (Medium)\tavailable",
            "gemini-4-carbon-high\tGemini 4 Carbon (High)\tavailable\textra-col",
        ].joined(separator: "\n")

        let parsed = try XCTUnwrap(ModelCatalog.parseAgyModels(mixedOutput))
        XCTAssertEqual(parsed.map(\.id), ["gemini-4-neon-medium", "gemini-4-carbon-high"])
        XCTAssertEqual(parsed[0].name, "Gemini 4 Neon", "第 3 欄尾碼不可混入顯示名，且應剝除 (XHigh)")
        XCTAssertEqual(parsed[0].levels, ["medium", "xhigh"])
        XCTAssertEqual(parsed[1].name, "Gemini 4 Carbon", "第 3、4 欄尾碼不可混入顯示名，且應剝除 (High)")

        // 第二欄為空、第三欄非空時，不可誤取第三欄當顯示名
        let emptySecondCol = "gemini-4-neon-high\t\tdefault\n"
        let parsedEmptyCol = try XCTUnwrap(ModelCatalog.parseAgyModels(emptySecondCol))
        XCTAssertEqual(parsedEmptyCol.first?.name, "gemini-4-neon-high")

        // 整份輸出只有表頭／縮排警告／錯誤行 → 回傳 nil 且不覆蓋既有快取
        let garbageOnly = [
            "id\tname",
            "model\tdisplay",
            "name\tlabel",
            "  warning\tplease re-login",
            "error\tnot logged in",
        ].joined(separator: "\n")
        XCTAssertNil(ModelCatalog.parseAgyModels(garbageOnly))

        let defaults = try makeDefaults("c3-preserve-cache")
        var payload = "gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)\n"
        let catalog = ModelCatalog(
            defaults: defaults,
            runner: { exe, _, _ in exe.contains("agy") ? .success(payload) : .notInstalled },
            codexExecutable: { nil },
            agyExecutable: { "/fake/agy" },
            log: { _, _ in },
            notify: {}
        )
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        catalog.refreshSync(isLaunch: true, now: t0)
        XCTAssertEqual(catalog.source(for: .agy), .cli)
        let savedData = try XCTUnwrap(defaults.data(forKey: ModelCatalog.Engine.agy.defaultsKey))

        payload = garbageOnly
        catalog.refreshSync(isLaunch: false, force: true, now: t0.addingTimeInterval(60))
        XCTAssertEqual(catalog.source(for: .agy), .cache)
        XCTAssertEqual(catalog.agyModels.map(\.id), ["gemini-4-neon-xhigh"])
        XCTAssertEqual(defaults.data(forKey: ModelCatalog.Engine.agy.defaultsKey), savedData)

        // Codex 的 slug 若不含 "-"（如 o3）仍須正常解析，不受 agy 規則影響
        let codexShortSlug = #"{"models":[{"slug":"o3","display_name":"o3","visibility":"list","default_reasoning_level":"medium","supported_reasoning_levels":["low","medium","high"]}]}"#
        let parsedCodex = try XCTUnwrap(ModelCatalog.parseCodexModels(codexShortSlug))
        XCTAssertEqual(parsedCodex.listed.map(\.id), ["o3"])
    }

    // MARK: - C4: cliEnvironment PATH enrichment & deduplication

    func testC4_CLIEnvironmentAppendsMissingRequiredPathsDeduplicatesAndPreservesOriginal() throws {
        let home = "/Users/tester"
        let basic = ModelCatalog.cliEnvironment(
            base: ["PATH": "/usr/bin:/bin", "LANG": "zh_TW.UTF-8"],
            home: home
        )
        XCTAssertEqual(
            basic["PATH"],
            "/usr/bin:/bin:/Users/tester/.local/bin:/opt/homebrew/bin:/usr/local/bin"
        )
        XCTAssertEqual(basic["LANG"], "zh_TW.UTF-8")

        let dedup = ModelCatalog.cliEnvironment(
            base: ["PATH": "/usr/bin:/opt/homebrew/bin:/custom/bin:/Users/tester/.local/bin:/usr/local/bin:/usr/bin"],
            home: home
        )
        let entries = (dedup["PATH"] ?? "").split(separator: ":").map(String.init)
        XCTAssertEqual(
            entries,
            ["/usr/bin", "/opt/homebrew/bin", "/custom/bin", "/Users/tester/.local/bin", "/usr/local/bin"]
        )

        let emptyBase = ModelCatalog.cliEnvironment(base: [:], home: home)
        XCTAssertEqual(
            emptyBase["PATH"],
            "/Users/tester/.local/bin:/opt/homebrew/bin:/usr/local/bin"
        )

        // 確認 defaultCLIRunner 實際套用 cliEnvironment，子程序看得到三個必備目錄
        let dir = try makeTempDir("c4-env")
        let printPathScript = try makeExecutableScript(in: dir, name: "print-path.sh", body: #"""
        #!/bin/sh
        printf '%s' "$PATH"
        """#)
        let result = ModelCatalog.defaultCLIRunner(executable: printPathScript, arguments: [], timeout: 5)
        switch result {
        case .success(let pathOutput):
            let runnerEntries = pathOutput.split(separator: ":").map(String.init)
            // 單元測試的子程序 HOME 是暫存根，不是使用者家目錄
            let testHome = try XCTUnwrap(ClaudeTestRoots.unitRoot).path
            let expectedHomeBin = (testHome as NSString).appendingPathComponent(".local/bin")
            XCTAssertTrue(runnerEntries.contains(expectedHomeBin), "子程序 PATH 應含 ~/.local/bin")
            XCTAssertTrue(runnerEntries.contains("/opt/homebrew/bin"), "子程序 PATH 應含 /opt/homebrew/bin")
            XCTAssertTrue(runnerEntries.contains("/usr/local/bin"), "子程序 PATH 應含 /usr/local/bin")
            XCTAssertEqual(runnerEntries.count, Set(runnerEntries).count, "子程序 PATH 應已去重")
        default:
            XCTFail("預期列印 PATH 腳本成功，實際為 \(result)")
        }
    }

    // MARK: - C5: parseCodexModels empty supported_reasoning_levels & default fallback

    func testC5_ParseCodexModelsHandlesEmptyLevelsNullDefaultAndMissingKey() throws {
        let json = #"""
        {
          "models": [
            {
              "slug": "gpt-high-only",
              "display_name": "GPT High Only",
              "visibility": "list",
              "default_reasoning_level": null,
              "supported_reasoning_levels": ["high", "xhigh"]
            },
            {
              "slug": "gpt-invalid-default",
              "display_name": "GPT Invalid Default",
              "visibility": "list",
              "default_reasoning_level": "ultra",
              "supported_reasoning_levels": [{"effort": "low"}, {"effort": "high"}]
            },
            {
              "slug": "gpt-has-medium",
              "display_name": "GPT Has Medium",
              "visibility": "list",
              "default_reasoning_level": null,
              "supported_reasoning_levels": ["low", "medium", "high"]
            },
            {
              "slug": "gpt-fixed-empty",
              "display_name": "GPT Fixed Empty",
              "visibility": "list",
              "default_reasoning_level": "medium",
              "supported_reasoning_levels": []
            },
            {
              "slug": "gpt-6-astra",
              "display_name": "GPT-6 Astra",
              "visibility": "list"
            }
          ]
        }
        """#

        let parsed = try XCTUnwrap(ModelCatalog.parseCodexModels(json))
        let byID = Dictionary(uniqueKeysWithValues: parsed.listed.map { ($0.id, $0) })

        // 只支援 ["high", "xhigh"] 且 default 為 null → 預設不可為 medium，應落於實際 levels 內（levels[count/2] == "xhigh"）
        let highOnly = try XCTUnwrap(byID["gpt-high-only"])
        XCTAssertEqual(highOnly.levels, ["high", "xhigh"])
        XCTAssertNotEqual(highOnly.defaultLevel, "medium")
        XCTAssertEqual(highOnly.defaultLevel, "xhigh")

        // default 不在 levels 內且不含 medium → 改從實際 levels 取 levels[count/2]
        let invalidDefault = try XCTUnwrap(byID["gpt-invalid-default"])
        XCTAssertEqual(invalidDefault.levels, ["low", "high"])
        XCTAssertEqual(invalidDefault.defaultLevel, "high")

        // default 為 null 且 levels 含 medium → 挑 "medium"
        let hasMedium = try XCTUnwrap(byID["gpt-has-medium"])
        XCTAssertEqual(hasMedium.levels, ["low", "medium", "high"])
        XCTAssertEqual(hasMedium.defaultLevel, "medium")

        // supported_reasoning_levels 明確為空陣列 → 固定型（levels 空、defaultLevel nil）
        let fixedEmpty = try XCTUnwrap(byID["gpt-fixed-empty"])
        XCTAssertEqual(fixedEmpty.levels, [])
        XCTAssertNil(fixedEmpty.defaultLevel)

        // supported_reasoning_levels key 缺漏 → 回退 builtin
        let missingKey = try XCTUnwrap(byID["gpt-6-astra"])
        XCTAssertEqual(missingKey.levels, CodexBridge.builtinLevels(for: "gpt-6-astra"))
        XCTAssertEqual(missingKey.defaultLevel, CodexBridge.builtinDefaultLevel(for: "gpt-6-astra"))

        // 透過 ModelCatalog 查詢時，固定型模型回傳空陣列而非被強制回退成 builtinLevels
        let defaults = try makeDefaults("c5-fixed-codex")
        let catalog = ModelCatalog(
            defaults: defaults,
            runner: { exe, _, _ in exe.contains("codex") ? .success(json) : .notInstalled },
            codexExecutable: { "/fake/codex" },
            agyExecutable: { nil },
            log: { _, _ in },
            notify: {}
        )
        catalog.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(catalog.codexLevels(for: "gpt-fixed-empty"), [])
        XCTAssertEqual(catalog.codexDefaultLevel(for: "gpt-high-only"), "xhigh")
    }

    // MARK: - C6: defaultCLIRunner non-blocking readabilityHandler & timeout handling

    func testC6_DefaultCLIRunnerReturnsPromptlyWhenGrandchildHoldsPipeOpen() throws {
        let dir = try makeTempDir("c6-grandchild")
        let pidFile = dir.appendingPathComponent("sleep.pid")
        let script = try makeExecutableScript(in: dir, name: "grandchild-pipe.sh", body: #"""
        #!/bin/sh
        printf 'gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)\n'
        printf 'gemini-4-carbon-high\tGemini 4 Carbon (High)\n'
        sleep 30 &
        printf '%s\n' "$!" > "$1"
        exit 0
        """#)
        defer { cleanupResidualProcess(pidFile: pidFile) }

        let start = Date()
        let result = ModelCatalog.defaultCLIRunner(executable: script, arguments: [pidFile.path], timeout: 5)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(elapsed, 3.0, "孫程序繼承 pipe 時應於 3 秒內返回，實際耗時 \(elapsed)s")
        switch result {
        case .success(let output):
            let parsed = try XCTUnwrap(ModelCatalog.parseAgyModels(output))
            XCTAssertEqual(parsed.map(\.id), ["gemini-4-neon-xhigh", "gemini-4-carbon-high"])
        default:
            XCTFail("預期成功並取得完整輸出，實際為 \(result)")
        }
    }

    func testC6_DefaultCLIRunnerTimesOutPromptlyWithoutHanging() throws {
        let dir = try makeTempDir("c6-timeout")
        let pidFile = dir.appendingPathComponent("slow.pid")
        let script = try makeExecutableScript(in: dir, name: "slow-timeout.sh", body: #"""
        #!/bin/sh
        printf '%s\n' "$$" > "$1"
        printf 'partial output before timeout\n'
        exec sleep 30
        """#)
        defer { cleanupResidualProcess(pidFile: pidFile) }

        let start = Date()
        let result = ModelCatalog.defaultCLIRunner(executable: script, arguments: [pidFile.path], timeout: 0.3)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertEqual(result, .timedOut)
        XCTAssertLessThan(elapsed, 3.0, "逾時程序應及時終止並返回，實際耗時 \(elapsed)s")
    }
}
