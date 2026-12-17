import XCTest
@testable import Workbench

/// Muse（Meta）圖示對應：右欄「正在跑」的指令字串與模型名
final class MuseBadgeTests: XCTestCase {
    func testCommandStringsMapToMuse() {
        XCTAssertEqual(SessionActivity.externalModel(in: "museapi \"畫一隻貓\""), "Muse")
        XCTAssertEqual(SessionActivity.externalModel(in: "museapi --model muse-image \"x\""), "Muse muse-image")
        XCTAssertEqual(SessionActivity.externalModel(in: "/usr/local/bin/museapi -m muse-spark 'hi'"), "Muse muse-spark")
        XCTAssertEqual(SessionActivity.externalModel(in: "cat a.txt | museapi \"摘要\""), "Muse")
        XCTAssertEqual(SessionActivity.externalModel(in: "muse2api"), "Muse")
        XCTAssertEqual(SessionActivity.externalModel(in: "python3 /Users/x/tools/muse2api.py --port 18610"), "Muse")
        // museapi 說明裡寫的真實啟動方式
        XCTAssertEqual(SessionActivity.externalModel(in: ".venv/bin/python -m uvicorn app:app --host 127.0.0.1 --port 18610"), "Muse")
        XCTAssertEqual(SessionActivity.externalModel(in: "cd ~/svc && set -a && . ./.env && set +a && .venv/bin/python -m uvicorn app:app --host 127.0.0.1 --port=18610"), "Muse")
    }

    func testMentioningTheNameIsNotMuse() {
        XCTAssertNil(SessionActivity.externalModel(in: "grep museapi notes.txt"))
        XCTAssertNil(SessionActivity.externalModel(in: "which muse2api"))
        XCTAssertNil(SessionActivity.externalModel(in: "python3 build.py --name muse2api"))
        XCTAssertNil(SessionActivity.externalModel(in: "echo museum"))
        XCTAssertNil(SessionActivity.externalModel(in: "python -m uvicorn app:app --port 8000"), "別的 uvicorn 服務不是 Muse")
        XCTAssertNil(SessionActivity.externalModel(in: "python -m uvicorn app:app --port 186100"))
    }

    func testBadgeInfoForModelNamesAndTags() {
        for (tag, text) in [("museapi", ""), ("muse2api", ""), ("Muse", ""),
                            ("muse-spark", "Spark"), ("muse-image", "Image"), ("muse-video", "Video"),
                            ("Muse muse-image", "Image"), ("MUSE-SPARK", "Spark")] {
            let i = ModelBadge.info(tag)
            XCTAssertEqual(i.tab, .muse, tag)
            XCTAssertEqual(i.text, text, tag)
        }
    }

    func testOtherNamesUnaffected() {
        XCTAssertEqual(ModelBadge.info("museum").tab, nil)
        XCTAssertEqual(ModelBadge.info("qwenapi").tab, .qwen)
        XCTAssertEqual(ModelBadge.info("DeepSeek deepseek-flash").tab, .deepseek)
        XCTAssertEqual(ModelBadge.info("groqfree").tab, .groq)
    }

    func testMuseIconLoadsAndIsColor() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/icons/muse.svg")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: file.path), "公版匯出會排除 muse.svg（Meta 商標）")
        XCTAssertNotNil(ModelTab.muse.image, "Resources/icons/muse.svg 要讀得到")
        let svg = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(svg.lowercased().contains("<script"), "圖示檔不可含 script")
        XCTAssertFalse(ModelTab.muse.monochrome)
        XCTAssertEqual(ModelTab.muse.title, "Muse")
    }
}
