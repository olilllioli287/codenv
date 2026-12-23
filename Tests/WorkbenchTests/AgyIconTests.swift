import XCTest
@testable import Workbench

/// 圖示代表工具：經 agy 跑的一律是 agy 的「A」，Gemini 星芒只給真的 Gemini。
/// 用假的 Antigravity.app（白底、中間一個紅圓），不靠這台電腦有沒有裝；比的是畫出來的樣子，圖示讀壞了就會失敗
final class AgyIconTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-icon-\(UUID().uuidString)")
        let app = dir.appendingPathComponent("Fake.app"), res = app.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: res, withIntermediateDirectories: true)
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "test.fake.agy.\(UUID().uuidString)", "CFBundlePackageType": "APPL", "CFBundleIconFile": "icon.png"], format: .xml, options: 0)
        try info.write(to: app.appendingPathComponent("Contents/Info.plist"))
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 256, height: 256).fill()
        NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1).setFill(); NSBezierPath(ovalIn: NSRect(x: 64, y: 64, width: 128, height: 128)).fill()
        NSGraphicsContext.restoreGraphicsState()
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: res.appendingPathComponent("icon.png"))
        AppIcons.agyApp = { app }
    }
    override func tearDownWithError() throws {
        AppIcons.agyApp = AppIcons.installedAgyApp
        try FileManager.default.removeItem(at: dir)
    }

    /// 假 App 的圖：中間紅、角落透明（白底去掉、裁到圓的邊）
    private func isFakeA(_ image: NSImage?) -> Bool {
        guard let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return false }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let mid = rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.deviceRGB), let corner = rep.colorAt(x: 1, y: 1) else { return false }
        return mid.redComponent > 0.9 && mid.greenComponent < 0.3 && mid.alphaComponent > 0.9 && corner.alphaComponent < 0.1
    }
    private func tab(_ command: String) throws -> ModelTab { try XCTUnwrap(ModelBadge.info(try XCTUnwrap(SessionActivity.externalModel(in: command), command)).tab, command) }
    private let viaAgy = ["agy -p hi", "agyp --model gemini-4-neon-high -p hi", "agy --model gemini-4-neon-xhigh", "agyp --model gemini-4-carbon", "agyp --model claude-sonnet-5-5-high -p hi", "agyp --model gpt-oss-120b-medium", "agy --model gemini"]
    private let agyPools = ["agy:gemini-4-neon-high", "agy:claude-sonnet-5-5", "agy:gpt-oss-120b-medium"]

    func testEverythingRunByAgyShowsItsMark() throws {
        for c in viaAgy { XCTAssertTrue(isFakeA(try tab(c).image), c); XCTAssertFalse(try tab(c).monochrome, c) }
        for m in agyPools { let g = UsagePool.of(model: m).glyph; XCTAssertTrue(isFakeA(g?.image), m); XCTAssertEqual(g?.template, false, m) }
        XCTAssertTrue(isFakeA(AppIcons.glyph(for: "agy")?.image), "輸入框下的用量條")
    }

    func testRealGeminiAndOthersKeepTheirOwn() throws {
        let star = try XCTUnwrap(ModelTab.gemini.image)
        XCTAssertFalse(isFakeA(star))
        for c in ["gemfree -m gemini-3.8-flash hi", "gemfree hi", "gdock 問題"] { XCTAssertTrue(try tab(c).image === star, c) }
        XCTAssertEqual(GadgetKind.gemini.icon, "sparkle", "網頁版 Gemini 的格子")
        XCTAssertTrue(UsagePool.of(model: nil).glyph?.image === ModelTab.claude.image)
        XCTAssertTrue(UsagePool.of(model: "codex:gpt-6.3-astra").glyph?.image === ModelTab.chatgpt.image)
    }

    /// 沒裝 App：同一個通用符號（跟著字色），不是 A、也不是星芒
    func testWithoutTheAppFallsBackToANeutralSymbol() throws {
        AppIcons.agyApp = { nil }
        for g in [AppIcons.glyph(for: "agy")] + agyPools.map({ UsagePool.of(model: $0).glyph }) {
            let g = try XCTUnwrap(g)
            XCTAssertTrue(g.template); XCTAssertFalse(isFakeA(g.image)); XCTAssertFalse(g.image === ModelTab.gemini.image)
        }
        for c in viaAgy { XCTAssertTrue(try tab(c).monochrome, c) }
    }

    /// 用量條取不到圖時的符號：換帳號模式與舊模式兩條路都不能是星芒
    func testUsageBarSymbolIsNotTheGeminiSparkle() {
        let m = UsageMonitor.makeForUnitTest()
        XCTAssertFalse(m.usesSwapAccountDisplay)
        XCTAssertNotEqual(m.agyGlanceGroup().symbol, "sparkle")
        m.agySwapMode = true
        m.agySwapAccounts = [AgySwapAccountDisplay(name: "alpha", isActive: true, state: .live, readAt: Date(), ageText: "", buckets: [], source: "syrtis")]
        XCTAssertTrue(m.usesSwapAccountDisplay)
        XCTAssertNotEqual(m.agyGlanceGroup().symbol, "sparkle")
    }
}
