import XCTest
@testable import Workbench

/// 使用者的用詞：Gemini 是桌面版，agy 是指令列版。經 agy 跑的不能只寫 Gemini
final class AgyWordsTests: XCTestCase {
    func testAgyChatErrorsSayAgy() {
        for (error, want) in [("權限不足", "agy：權限不足"), (nil, "agy：agy 回報錯誤")] as [(String?, String)] {
            let bridge = AgyBridge(session: UUID(), model: "unit-test-model")
            _ = bridge.outgoing(["type": "user", "uuid": "m", "message": ["role": "user", "content": "嗨"]])
            var r: [String: Any] = ["status": "ERROR"]
            if let error { r["error"] = error }
            XCTAssertEqual(bridge.incoming(["event": "result", "result": r]).compactMap { $0["result"] as? String }, [want])
        }
    }

    func testModelListTabAndCarriedNames() {
        XCTAssertEqual(ModelTab.popoverCases.map(\.title), ["Claude", "agy", "ChatGPT", "Copilot", "本機"])
        for dir in ["agy", "codenv-test-agy"] { XCTAssertEqual(Transcripts.family(URL(fileURLWithPath: "/x/\(dir)/a.jsonl")), "agy") }
        XCTAssertEqual(Transcripts.family(URL(fileURLWithPath: "/x/codex/a.jsonl")), "Codex")
        XCTAssertEqual(ModelCarry.family(URL(fileURLWithPath: "/x/agy/a.jsonl")), "agy")
    }

    /// 免費 API 不是桌面版，沒指定模型也要寫清楚；桌面版照舊
    func testFreeAPIIsNotTheDesktopApp() {
        XCTAssertEqual(SessionActivity.externalModel(in: "gemfree hi"), "Gemini API（免費）")
        XCTAssertEqual(SessionActivity.externalModel(in: "gdock hi"), "Gemini 桌面版")
        XCTAssertEqual(ModelBadge.info("Gemini API（免費）").tab, .gemini)
        let it = RunningItem(id: "p", text: "gemfree hi", since: Date(), background: true, kind: "bash", pid: 1, tag: "Gemini API（免費）")
        XCTAssertEqual(RunningRowText.name(it), "Gemini API（免費）")
    }

    /// 以前換模型時寫進紀錄的交接是「Gemini」：再匯出、再交接都照樣只留使用者自己打的字，舊的回答一則不少
    func testOldHandoffsWithTheOldNameStillRead() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-words-\(UUID().uuidString)/agy")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        for name in ["Gemini", "agy"] {
            let note = "\n\n" + ModelCarry.marker + "這個聊天室前面是用「\(name)」聊的，那段對話不在你的紀錄裡。\n<<<\n【使用者】\n舊問題\n\n【\(name)】\n舊回答\n>>>\n接著回答我上面這則訊息。"
            let rows: [[String: Any]] = [["type": "user", "message": ["role": "user", "content": "新問題" + note]],
                                         ["type": "assistant", "message": ["id": "m", "role": "assistant", "content": [["type": "text", "text": "新回答"]]]]]
            let file = dir.appendingPathComponent(name + ".jsonl")
            try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(Transcripts.turns(file, model: Transcripts.family(file)).map(\.text), ["新問題", "新回答"], name)
            let carried = ModelCarry.turns(file)
            XCTAssertEqual(carried.map(\.text), ["新問題", "新回答"], name)
            XCTAssertTrue(ModelCarry.render(carried, model: ModelCarry.family(file)).contains("【agy】\n新回答"), name)
        }
    }
}
