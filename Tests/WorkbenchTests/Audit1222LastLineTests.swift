import Foundation
import XCTest
@testable import Workbench

/// 引擎結束前最後一行沒有換行：完整的要收，半截的不算一行，也不能黏到下一次啟動。真的開一支程序（假 agy）跑。
final class Audit1222LastLineTests: XCTestCase {
    private static let ack = #"{"event":"step_update","step_update":{"step_type":"user_input","step_index":1,"state":"DONE"}}"#

    /// 假 agy：讀到一則訊息後執行 body（$n＝第幾次啟動），然後結束
    private func session(_ body: String) throws -> ChatSession {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("last-line-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("fake.sh")
        try """
        n=$(( $(cat count 2>/dev/null || echo 0) + 1 )); echo $n > count
        ack='\(Self.ack)'
        IFS= read -r line
        \(body)
        """.write(to: script, atomically: true, encoding: .utf8)
        let sink = EventLog.testSink
        EventLog.testSink = { _, _ in }
        let s = ChatSession(claudeSession: UUID(), directory: dir.path)
        s.agyModel = "fake"
        s.fakeAgyForTest = (script, dir.appendingPathComponent("fake.jsonl"), nil)
        addTeardownBlock {
            s.terminate()
            EventLog.testSink = sink
            try? FileManager.default.removeItem(at: dir)
        }
        return s
    }

    /// 送一則、等程序結束。回傳：這則有沒有被確認、過程中送到畫面的錯誤
    private func turn(_ s: ChatSession, _ id: String = UUID().uuidString) -> (acked: Bool, errors: [String]) {
        var acked = false, errors: [String] = []
        s.onLine = { _, o in if o["is_error"] as? Bool == true { errors.append(o["result"] as? String ?? "?") } }
        let ended = expectation(description: "程序結束")
        s.onExit = { _, _ in ended.fulfill() }
        XCTAssertTrue(s.send(text: id, images: [], uuid: id, now: false, deliveryTimeout: nil,
                             onDelivery: { if $0 { acked = true } }, preassembledWireText: id))
        wait(for: [ended], timeout: 10)
        // 「已確認」是延後一輪主佇列才通知的（ChatSession.resolveDelivery），最後一行跟程序結束在同一輪處理時會排在 onExit 後面
        let settled = expectation(description: "確認通知送完")
        DispatchQueue.main.async { settled.fulfill() }
        wait(for: [settled], timeout: 10)
        return (acked, errors)
    }

    func testWholeLastLineWithoutNewlineIsDelivered() throws {
        // 「程序結束」和「輸出讀完」誰先到不一定，多跑幾次
        for i in 0..<20 {
            XCTAssertTrue(turn(try session(#"printf '%s' "$ack""#)).acked, "第 \(i) 次漏收最後一行")
        }
    }

    func testLastLineAfterLargeOutputIsDelivered() throws {
        // 前面塞 2 MB：程序結束時管線裡一定還有沒讀完的
        let body = #"head -c 2000000 /dev/zero | tr '\0' ' '; printf '%s' "$ack""#
        for i in 0..<5 { XCTAssertTrue(turn(try session(body)).acked, "第 \(i) 次漏收最後一行") }
    }

    func testLastLineIsDeliveredWhenChildKeepsOutputOpen() throws {
        let s = try session(#"sleep 4 & printf '%s' "$ack""#)
        let start = Date()
        XCTAssertTrue(turn(s).acked)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3, "不能等到子程序放手才收尾")
    }

    func testPartialLastLineIsNotALineAndDoesNotLeakIntoNextRun() throws {
        let s = try session(#"""
        if [ $n = 1 ]; then printf '%s' '{"event":"step_upd'; else printf '%s\n' "$ack"; fi
        """#)
        let first = turn(s)
        XCTAssertFalse(first.acked)
        XCTAssertFalse(first.errors.contains { $0.contains("無法解析") }, "半截的不能當成協定錯誤：\(first.errors)")
        XCTAssertTrue(turn(s).acked, "上一次的半截黏到這次的第一行")
    }

    func testStoppedRunLeavesNothingForNextRun() throws {
        let s = try session(#"""
        if [ $n = 1 ]; then printf '%s' "$ack"; touch printed; exec sleep 30; else printf '%s' "$ack"; fi
        """#)
        var late = false
        XCTAssertTrue(s.send(text: "a", images: [], uuid: "a", now: false, deliveryTimeout: nil,
                             onDelivery: { if $0 { late = true } }, preassembledWireText: "a"))
        let printed = URL(fileURLWithPath: s.directory).appendingPathComponent("printed").path
        let end = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: printed), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(late, "還沒收到換行、程序也還在，不能先送出")
        s.terminate()
        XCTAssertTrue(turn(s, "b").acked)
        XCTAssertFalse(late, "停掉的那次留下的輸出不能算到後面")
    }

    func testWindowsLineEndingsAreAccepted() throws {
        XCTAssertTrue(turn(try session(#"printf '%s\r\n' "$ack""#)).acked)
        XCTAssertTrue(turn(try session(#"printf '%s\r' "$ack""#)).acked, "最後一行只剩 CR")
    }
}
