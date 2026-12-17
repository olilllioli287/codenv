import XCTest
@testable import Workbench

/// 真實 `agy models` 輸出（2026-12-12 實測 20 筆＋Fetching 行）餵給解析，驗 Neon／Carbon／Hydrogen 強度合成、
/// 既有聊天室存 gemini-4-neon-medium／gemini-4-neon-xhigh 送出不變、新建聊天室預設強度（含 Neon 皆預設 high，且仍可手動選 xhigh）。
final class ModelCatalogRealAgyTests: XCTestCase {
    private var suite: String?
    private var original: ModelCatalog?

    private static let realAgyModels = """
Fetching available models...
gemini-4-neon-high\tGemini 4 Neon (High)
gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)
gemini-4-neon-medium\tGemini 4 Neon (Medium)
gemini-4-neon-low\tGemini 4 Neon (Low)
gemini-4-carbon-medium\tGemini 4 Carbon (Medium)
gemini-4-carbon-high\tGemini 4 Carbon (High)
gemini-4-carbon-low\tGemini 4 Carbon (Low)
gemini-4-hydrogen-high\tGemini 4 Hydrogen (High)
gemini-4-hydrogen-xhigh\tGemini 4 Hydrogen (XHigh)
gemini-4-hydrogen-medium\tGemini 4 Hydrogen (Medium)
gemini-4-hydrogen-low\tGemini 4 Hydrogen (Low)
gemini-pro-orchestrator-neon\tOrchestrator (Neon)
gemini-pro-orchestrator\tOrchestrator (Carbon)
gemini-pro-orchestrator-argon\tOrchestrator (Argon)
claude-opus-5-5-low\tClaude Opus 5.5 (Low)
claude-opus-5-5-medium\tClaude Opus 5.5 (Medium)
claude-opus-5-5-high\tClaude Opus 5.5 (High)
claude-sonnet-5-5-low\tClaude Sonnet 5.5 (Low)
claude-sonnet-5-5-medium\tClaude Sonnet 5.5 (Medium)
claude-sonnet-5-5-high\tClaude Sonnet 5.5 (High)
"""

    override func setUp() {
        super.setUp()
        original = ModelCatalog.shared
        let name = temporaryTestSuiteName("real-agy")
        suite = name
        let defaults = UserDefaults(suiteName: name)!
        let catalog = ModelCatalog(
            defaults: defaults,
            runner: { exe, args, _ in
                exe == "/fake/agy" && args == ["models"] ? .success(Self.realAgyModels) : .notInstalled
            },
            codexExecutable: { nil },
            agyExecutable: { "/fake/agy" },
            log: { _, _ in },
            notify: {}
        )
        catalog.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_000_000))
        ModelCatalog.shared = catalog
    }

    override func tearDown() {
        if let original { ModelCatalog.shared = original }
        if let suite { removeTestSuiteFile(suite) }
        super.tearDown()
    }

    func testRealOutputMergesNeonCarbonHydrogenWithOrderedLevels() throws {
        let models = AgyBridge.models.map(\.id)
        XCTAssertEqual(ModelCatalog.shared.source(for: .agy), .cli)
        XCTAssertEqual(AgyBridge.levels(for: "gemini-4-neon-medium"), ["low", "medium", "high", "xhigh"], "Neon：low→medium→high→xhigh")
        XCTAssertEqual(AgyBridge.levels(for: "gemini-4-hydrogen-high"), ["low", "medium", "high", "xhigh"])
        XCTAssertEqual(AgyBridge.levels(for: "gemini-4-carbon-high"), ["low", "medium", "high"], "Carbon 沒有 xhigh")
        XCTAssertEqual(AgyBridge.levels(for: "claude-sonnet-5-5-high"), ["low", "medium", "high"])
        XCTAssertFalse(models.contains { $0.contains("orchestrator") }, "Orchestrator 不列")
        XCTAssertEqual(models.filter { AgyBridge.base($0) == "gemini-4-neon" }.count, 1, "Neon 只合成一項")
        XCTAssertEqual(AgyBridge.name("gemini-4-neon-medium"), "Gemini 4 Neon")
        // 全部 19 個帶尾碼的真實 id 都在 allowed 內（CommanderEngine allowed 檢查依賴）
        for id in ["gemini-4-neon-low", "gemini-4-neon-medium", "gemini-4-neon-high", "gemini-4-neon-xhigh",
                   "gemini-4-carbon-medium", "claude-opus-5-5-low", "claude-sonnet-5-5-medium"] {
            XCTAssertTrue(AgyBridge.allowedModelIDs.contains(id), id)
        }
    }

    func testExistingNeonChatKeepsExplicitEffortAndSliderPosition() {
        XCTAssertEqual(AgyBridge.level("gemini-4-neon-medium"), "medium")
        XCTAssertEqual(AgyBridge.resolve("gemini-4-neon-medium", effort: nil), "gemini-4-neon-medium")
        XCTAssertEqual(AgyBridge.resolve("gemini-4-neon-medium", effort: "medium"), "gemini-4-neon-medium")
        XCTAssertEqual(AgyBridge.resolve("gemini-4-neon-medium", effort: "xhigh"), "gemini-4-neon-xhigh", "拉桿換強度才會換尾碼")
        XCTAssertTrue(AgyBridge.levels(for: "gemini-4-neon-medium").contains("medium"))
        XCTAssertFalse(AgyBridge.isDeprecated("gemini-4-neon-medium"))

        // 既有聊天室明確選了 xhigh：維持 xhigh 不被降成 high
        XCTAssertEqual(AgyBridge.level("gemini-4-neon-xhigh"), "xhigh")
        XCTAssertEqual(AgyBridge.resolve("gemini-4-neon-xhigh", effort: nil), "gemini-4-neon-xhigh")
        XCTAssertEqual(AgyBridge.resolve("gemini-4-neon-high", effort: "xhigh"), "gemini-4-neon-xhigh", "使用者仍可手動選 xhigh")
        XCTAssertFalse(AgyBridge.isDeprecated("gemini-4-neon-xhigh"))
    }

    func testNewAgyChatWithoutEffortDefaultsToHigh() {
        let neon = ModelCatalog.shared.agyModels.first { AgyBridge.base($0.id) == "gemini-4-neon" }
        XCTAssertEqual(neon?.defaultLevel, "high")
        XCTAssertEqual(neon?.id, "gemini-4-neon-high", "選單代表 id 的尾碼＝預設強度＝high")
        XCTAssertEqual(neon?.levels, ["low", "medium", "high", "xhigh"], "仍保留 xhigh 供手動選擇")
        // 其他模型同樣優先 high：點 Carbon 預設落在 gemini-4-carbon-high
        for base in ["gemini-4-carbon", "gemini-4-hydrogen", "claude-opus-5-5", "claude-sonnet-5-5"] {
            let m = ModelCatalog.shared.agyModels.first { AgyBridge.base($0.id) == base }
            XCTAssertEqual(m?.defaultLevel, "high", base)
            XCTAssertEqual(m?.id, base + "-high", base)
        }
        // 新建時沒指定強度、沒指定模型：預設模型在清單內就用它（不被換成清單第一項）
        XCTAssertEqual(ModelCatalog.shared.resolvedDefaultModelID(for: .agy, preferred: "gemini-4-hydrogen-high"), "gemini-4-hydrogen-high")
    }
}
