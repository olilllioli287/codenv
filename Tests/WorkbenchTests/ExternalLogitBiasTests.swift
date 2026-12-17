import XCTest
@testable import Workbench

final class ExternalLogitBiasTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("logit-bias-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func write(_ text: String, name: String = "bias.json") throws -> String {
        let url = dir.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    func testMissingFileReturnsNil() {
        XCTAssertNil(LocalBridge.externalLogitBias(path: dir.appendingPathComponent("nope.json").path))
    }

    func testLoadsTokenIdKeysAndSkipsInvalidEntries() throws {
        let path = try write(#"{"100": 3, "200": -6, "abc": 1, "300": 999, "400": "x"}"#)
        let bias = LocalBridge.externalLogitBias(path: path)
        XCTAssertEqual(bias?["100"], 3)
        XCTAssertEqual(bias?["200"], -6)
        XCTAssertNil(bias?["abc"], "key 不是 token id 要略過")
        XCTAssertNil(bias?["300"], "超過 ±100 的數值要略過")
        XCTAssertNil(bias?["400"], "不是數字要略過")
    }

    func testBrokenJsonReturnsNilWithoutCrashing() throws {
        XCTAssertNil(LocalBridge.externalLogitBias(path: try write("{壞掉")))
    }

    func testCacheFollowsFileModification() throws {
        let path = try write(#"{"1": 3}"#)
        XCTAssertEqual(LocalBridge.externalLogitBias(path: path)?["1"], 3)
        try write(#"{"1": 2, "2": -6}"#)
        // 修改時間要不同才會重讀（檔案系統時間精度內可能相同，手動推後一秒）
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: path)
        let again = LocalBridge.externalLogitBias(path: path)
        XCTAssertEqual(again?["1"], 2)
        XCTAssertEqual(again?["2"], -6)
    }

    func testDefaultPathIsUnderQwenlocalShare() {
        XCTAssertTrue(LocalBridge.zhtwLogitBiasDefaultPath.hasSuffix("/.local/share/qwenlocal/zhtw-logit-bias.json"))
    }
}
