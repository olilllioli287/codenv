import Foundation
import XCTest
@testable import Workbench

/// 12/22 審查第 5 條：長單行輸出每收一塊就從頭找換行。切行結果要跟原本一樣，時間不能隨行長平方成長。
final class Audit1222LineSplitTests: XCTestCase {
    /// 把整段輸出切成指定大小的塊餵進真的 ChatSession，收回它解析出來的事件
    private func events(_ stream: Data, chunk: (Int) -> Int) -> [[String: Any]] {
        let session = ChatSession(claudeSession: UUID(), directory: NSTemporaryDirectory())
        var out: [[String: Any]] = []
        session.onLine = { _, obj in out.append(obj) }
        var i = 0, n = 0
        while i < stream.count {
            let size = max(1, chunk(n)); n += 1
            session.receiveForTest(stream.subdata(in: i..<min(stream.count, i + size)))
            i += size
        }
        return out
    }

    private func line(_ text: String) -> Data {
        try! JSONSerialization.data(withJSONObject: ["type": "audit", "t": text]) + Data([0x0a])
    }

    func testEveryChunkSizeGivesSameLines() {
        // 多位元組（中文 3 位元組、emoji 4 位元組）、空行、壞掉的一行、最後一行沒有換行
        let texts = ["一", "繁體中文，跨區塊 🐈‍⬛ 測試", "ascii", String(repeating: "長", count: 50)]
        var stream = Data()
        for t in texts { stream += line(t) }
        stream += Data([0x0a, 0x0a])
        stream += Data("{壞掉\n".utf8)
        stream += line("尾巴前一行")
        stream += line("沒有換行就結束").dropLast()
        let want = texts + ["尾巴前一行"]
        for size in 1...stream.count {      // 每一種切法都走過：換行與多位元組字元都會剛好落在邊界
            XCTAssertEqual(events(stream) { _ in size }.compactMap { $0["t"] as? String }, want, "每塊 \(size) 位元組")
        }
    }

    func testUnfinishedLineIsDeliveredWhenNewlineArrivesLater() {
        let session = ChatSession(claudeSession: UUID(), directory: NSTemporaryDirectory())
        var got: [String] = []
        session.onLine = { _, o in got.append(o["t"] as? String ?? "?") }
        let whole = line("晚到的換行")
        session.receiveForTest(whole.dropLast())
        XCTAssertEqual(got, [], "還沒收到換行，不能先送出")
        session.receiveForTest(Data([0x0a]) + line("下一行"))
        XCTAssertEqual(got, ["晚到的換行", "下一行"])
    }

    func testLongLineTimeGrowsLinearly() {
        func best(_ mb: Int) -> Double {
            let data = line(String(repeating: "iVBORw0KGgoAAAANSUhEUgAA", count: mb * 1_048_576 / 24))
            return (0..<3).map { _ in
                let t = Date()
                XCTAssertEqual(events(data) { _ in 65_536 }.count, 1)
                return Date().timeIntervalSince(t)
            }.min()!
        }
        let one = best(1), eight = best(8)
        print(String(format: "長單行（除錯版）：1 MB %.0f 毫秒、8 MB %.0f 毫秒、%.1f 倍", one * 1000, eight * 1000, eight / one))
        XCTAssertLessThan(eight / one, 20, "8 倍長應該約 8 倍時間；平方成長會接近 64 倍")
    }
}
