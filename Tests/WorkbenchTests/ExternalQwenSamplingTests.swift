import XCTest
@testable import Workbench

final class ExternalQwenSamplingTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String = "ext-qwen-sampling-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    /// 產生長度恰好 100 字、且尾端 80 字含超過 20 種不同字元的測試段落。
    private func makeRepeatedParagraph100() -> String {
        let paragraph = "先檢查系統架構裡的狀態同步流程，確認每個模組在非同步回呼期間都不會覆寫彼此的暫存資料；接著比對輸入參數、邊界條件與錯誤恢復順序，確保重試策略與資源釋放邏輯完全一致，最後再整理關鍵結論供下一階段驗證使用"
        XCTAssertEqual(paragraph.count, 100)
        XCTAssertGreaterThanOrEqual(Set(paragraph.suffix(80)).count, 20)
        return paragraph
    }

    /// 產生約 3000 字、各段互異的正常長思考文字。
    private func makeNormalLongThinking() -> String {
        let topics = [
            "記憶體配置與緩衝區邊界",
            "網路連線逾時與重連退避",
            "串流解析器跨分塊標記處理",
            "檔案鎖定與原子寫入保證",
            "介面主執行緒事件排程順序",
            "上下文壓縮門檻與摘要品質",
        ]
        var result = ""
        for i in 1...63 {
            let topic = topics[i % topics.count]
            result += "步驟\(String(format: "%02d", i))（編號#\(1000 + i * 17)）：檢視\(topic)，驗證第\(i)條假設與對應指標\(i * 31)是否吻合預期。\n"
        }
        XCTAssertGreaterThanOrEqual(result.count, 2900)
        return result
    }

    // MARK: - 取樣參數

    func testExternalSamplingParamsValues() throws {
        let thinking = LocalBridge.externalSamplingParams(thinking: true)
        XCTAssertEqual(try XCTUnwrap(thinking["temperature"] as? Double), 0.6, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(thinking["top_p"] as? Double), 0.95, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(thinking["top_k"] as? Int), 20)
        XCTAssertEqual(try XCTUnwrap(thinking["presence_penalty"] as? Double), 1.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(thinking["frequency_penalty"] as? Double), 0.1, accuracy: 1e-9)

        let nonThinking = LocalBridge.externalSamplingParams(thinking: false)
        XCTAssertEqual(try XCTUnwrap(nonThinking["temperature"] as? Double), 0.7, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(nonThinking["top_p"] as? Double), 0.8, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(nonThinking["top_k"] as? Int), 20)
        XCTAssertEqual(try XCTUnwrap(nonThinking["presence_penalty"] as? Double), 1.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(nonThinking["frequency_penalty"] as? Double), 0.1, accuracy: 1e-9)
    }

    func testExternalQwenRequestBodyIncludesSamplingParamsForHighAndLowEffort() throws {
        let dir = try makeTempDir("ext-sampling-body")

        func captureBody(effort: String) throws -> [String: Any] {
            let bridge = LocalBridge(session: UUID(), directory: dir.path, model: "ext:qwen4-35b-a3b-custom-qwen4-zhtw")
            defer { try? FileManager.default.removeItem(at: bridge.transcriptURL) }
            bridge.effort = effort
            bridge.externalBaseURLProvider = { URL(string: "http://127.0.0.1:8080/v1") }
            bridge.ensureExternalServer = { _, done in done(nil); return UUID() }

            var capturedBody: Data?
            bridge.sseFactory = { request, _, onEvent, onDone in
                capturedBody = request.httpBody
                onEvent(["choices": [["delta": ["content": "完成"], "finish_reason": "stop"]]])
                onDone(nil)
                return nil
            }
            bridge.outgoing([
                "type": "user",
                "uuid": UUID().uuidString.lowercased(),
                "message": ["role": "user", "content": "測試取樣參數"]
            ])
            let bodyData = try XCTUnwrap(capturedBody)
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        }

        let highJSON = try captureBody(effort: "high")
        XCTAssertEqual((highJSON["temperature"] as? NSNumber)?.doubleValue ?? -1, 0.6, accuracy: 1e-9)
        XCTAssertEqual((highJSON["top_p"] as? NSNumber)?.doubleValue ?? -1, 0.95, accuracy: 1e-9)
        XCTAssertEqual((highJSON["top_k"] as? NSNumber)?.intValue, 20)
        XCTAssertEqual((highJSON["presence_penalty"] as? NSNumber)?.doubleValue ?? -1, 1.5, accuracy: 1e-9)
        XCTAssertEqual((highJSON["frequency_penalty"] as? NSNumber)?.doubleValue ?? -1, 0.1, accuracy: 1e-9)
        let highKwargs = try XCTUnwrap(highJSON["chat_template_kwargs"] as? [String: Any])
        XCTAssertEqual(highKwargs["enable_thinking"] as? Bool, true)

        let lowJSON = try captureBody(effort: "low")
        XCTAssertEqual((lowJSON["temperature"] as? NSNumber)?.doubleValue ?? -1, 0.7, accuracy: 1e-9)
        XCTAssertEqual((lowJSON["top_p"] as? NSNumber)?.doubleValue ?? -1, 0.8, accuracy: 1e-9)
        XCTAssertEqual((lowJSON["top_k"] as? NSNumber)?.intValue, 20)
        XCTAssertEqual((lowJSON["presence_penalty"] as? NSNumber)?.doubleValue ?? -1, 1.5, accuracy: 1e-9)
        XCTAssertEqual((lowJSON["frequency_penalty"] as? NSNumber)?.doubleValue ?? -1, 0.1, accuracy: 1e-9)
        let lowKwargs = try XCTUnwrap(lowJSON["chat_template_kwargs"] as? [String: Any])
        XCTAssertEqual(lowKwargs["enable_thinking"] as? Bool, false)
    }

    // MARK: - ThinkRepetitionGuard 單元測試

    func testRepetitionGuardTriggersOnParagraphRepeatedFourTimes() {
        let para = makeRepeatedParagraph100()
        var guardObj = LocalBridge.ThinkRepetitionGuard()
        XCTAssertTrue(guardObj.feed(String(repeating: para, count: 4)))
    }

    func testRepetitionGuardTriggersAtThreeAndNotAtTwo() {
        let para = makeRepeatedParagraph100()

        var guardTwo = LocalBridge.ThinkRepetitionGuard()
        XCTAssertFalse(guardTwo.feed(String(repeating: para, count: 2)), "重複 2 次不應觸發")

        var guardThree = LocalBridge.ThinkRepetitionGuard()
        XCTAssertTrue(guardThree.feed(String(repeating: para, count: 3)), "重複 3 次應正好觸發")
    }

    func testRepetitionGuardDoesNotTriggerOnNormalLongThinking() {
        let longThought = makeNormalLongThinking()
        var guardObj = LocalBridge.ThinkRepetitionGuard()
        XCTAssertFalse(guardObj.feed(longThought))
    }

    func testRepetitionGuardIgnoresLowDiversityRepetition() {
        var sameCharGuard = LocalBridge.ThinkRepetitionGuard()
        XCTAssertFalse(sameCharGuard.feed(String(repeating: "a", count: 800)))

        let divider = String(repeating: "=", count: 80) + "\n"
        var dividerGuard = LocalBridge.ThinkRepetitionGuard()
        XCTAssertFalse(dividerGuard.feed(String(repeating: divider, count: 10)))
    }

    func testRepetitionGuardSkipsUnclosedCodeFenceAndTriggersAfterClosing() {
        let codeLine = "let result = computeTransitionMatrix(state: currentState, weight: normalizedWeight, index: slotIndex) // verify\n"
        XCTAssertGreaterThanOrEqual(codeLine.count, 80)
        XCTAssertGreaterThanOrEqual(Set(codeLine.suffix(80)).count, 20)

        var guardObj = LocalBridge.ThinkRepetitionGuard()
        let insideFence = "```swift\n" + String(repeating: codeLine, count: 3)
        XCTAssertFalse(guardObj.feed(insideFence), "未關閉程式碼圍欄內重複 3 次不應觸發")

        let afterClose = "```\n" + codeLine
        XCTAssertTrue(guardObj.feed(afterClose), "程式碼圍欄關閉後再重複應觸發")
    }

    func testRepetitionGuardInlineTripleBacktickInProseDoesNotDisableDetection() {
        let para = makeRepeatedParagraph100()
        var guardObj = LocalBridge.ThinkRepetitionGuard()
        _ = guardObj.feed("我會用 ``` 包起來再說明。")
        XCTAssertTrue(guardObj.feed(String(repeating: para, count: 4)), "行中的 ``` 不算圍欄，重複仍要觸發")
    }

    func testRepetitionGuardFenceAcrossChunkBoundaryAndHighThresholdInsideFence() {
        let codeLine = "let result = computeTransitionMatrix(state: currentState, weight: normalizedWeight, index: slotIndex) // verify\n"
        var guardObj = LocalBridge.ThinkRepetitionGuard()
        _ = guardObj.feed("``")          // 圍欄標記被切在兩個 chunk
        _ = guardObj.feed("`swift\n")
        XCTAssertFalse(guardObj.feed(String(repeating: codeLine, count: 4)), "圍欄內重複 4 次（未達 6 次）不觸發")
        XCTAssertTrue(guardObj.feed(String(repeating: codeLine, count: 4)), "圍欄內累積重複 ≥ 6 次仍要擋（真正的無限迴圈）")
    }

    func testRepetitionGuardMatchesBetweenChunkedAndSingleFeed() {
        func feedInChunks(_ text: String, size: Int) -> Bool {
            var guardObj = LocalBridge.ThinkRepetitionGuard()
            var index = text.startIndex
            while index < text.endIndex {
                let end = text.index(index, offsetBy: size, limitedBy: text.endIndex) ?? text.endIndex
                if guardObj.feed(String(text[index..<end])) {
                    return true
                }
                index = end
            }
            return false
        }

        let repeated = String(repeating: makeRepeatedParagraph100(), count: 4)
        var singleRepeated = LocalBridge.ThinkRepetitionGuard()
        XCTAssertEqual(feedInChunks(repeated, size: 30), singleRepeated.feed(repeated))
        XCTAssertTrue(feedInChunks(repeated, size: 30))

        let normal = makeNormalLongThinking()
        var singleNormal = LocalBridge.ThinkRepetitionGuard()
        XCTAssertEqual(feedInChunks(normal, size: 30), singleNormal.feed(normal))
        XCTAssertFalse(feedInChunks(normal, size: 30))
    }


    // MARK: - 短週期循環（4～20 字片段連續重複 8 次；00.09.50）

    /// 自己造的同形狀循環：10 字、用字少（只有 9 種）的短句無限接下去
    private let shortLoopUnit = "後說明我後確認後繼續"

    func testRepetitionGuardTriggersOnShortPeriodLoopWithFewUniqueCharacters() {
        XCTAssertLessThan(Set(shortLoopUnit).count, LocalBridge.ThinkRepetitionGuard.minUniqueCharacters, "這段循環用字少，舊規則會因低多樣性放過")
        var guardObj = LocalBridge.ThinkRepetitionGuard()
        let prefix = "好的，我先整理一下接下來的步驟。\n"
        XCTAssertTrue(guardObj.feed(prefix + String(repeating: shortLoopUnit, count: 12)), "連續重複 12 次應中止")
    }

    func testRepetitionGuardShortLoopNeedsEightRepeatsAndIsNotTriggeredAtSix() {
        var six = LocalBridge.ThinkRepetitionGuard()
        XCTAssertFalse(six.feed("說明：" + String(repeating: shortLoopUnit, count: 6) + "。然後我們繼續討論別的主題，這一段很長很長很長很長很長很長很長很長。"))
        var many = LocalBridge.ThinkRepetitionGuard()
        XCTAssertTrue(many.feed(String(repeating: shortLoopUnit, count: 10)))
    }

    func testRepetitionGuardShortLoopTriggersWhenFedInSmallChunks() {
        var guardObj = LocalBridge.ThinkRepetitionGuard()
        var triggered = false
        for _ in 0..<40 {
            if guardObj.feed(shortLoopUnit) { triggered = true; break }
        }
        XCTAssertTrue(triggered, "逐段串流進來也要在合理次數內觸發")
    }

    func testRepetitionGuardShortLoopIgnoresSingleCharacterRunsAndDividers() {
        var guardObj = LocalBridge.ThinkRepetitionGuard()
        XCTAssertFalse(guardObj.feed("| a | b |\n|" + String(repeating: "-", count: 60) + "|" + String(repeating: "-", count: 60) + "|\n"))
        var spaces = LocalBridge.ThinkRepetitionGuard()
        XCTAssertFalse(spaces.feed("結果：" + String(repeating: " ", count: 200) + "完"))
        var ab = LocalBridge.ThinkRepetitionGuard()
        XCTAssertFalse(ab.feed(String(repeating: "ab", count: 100)), "週期小於 4 的長串不算循環")
        var laugh = LocalBridge.ThinkRepetitionGuard()
        XCTAssertFalse(laugh.feed(String(repeating: "哈", count: 120)))

        // 純標點、數字、空白的長串重複（零初始化陣列、寬表格的分隔列）是正常內容
        var zeros = LocalBridge.ThinkRepetitionGuard()
        XCTAssertFalse(zeros.feed("int data[] = {" + String(repeating: "0.0, ", count: 40) + "};"))
        var wideTable = LocalBridge.ThinkRepetitionGuard()
        XCTAssertFalse(wideTable.feed(String(repeating: "| --- ", count: 12) + "|\n"))
    }

    func testRepetitionGuardShortLoopDoesNotTriggerOnNormalProseCodeTableAndList() {
        let prose = "在 C++ 裡，指標保存的是記憶體位址；參考（reference）則是某個變數的別名。兩者的差異在於：指標可以重新指向別的物件，也可以是 nullptr，參考一旦綁定就不能改指向。初學時常見的錯誤，是把兩者混為一談，導致在傳遞參數時產生非預期的複製。"
        let code = """
        ```cpp
        #include <iostream>
        int main() {
            for (int i = 0; i < 10; ++i) {
                std::cout << i << "\n";
            }
            return 0;
        }
        ```
        """
        let table = "| 編號 | 名稱 | 說明 |\n|------|------|------|\n| 1 | 變數 | 儲存資料 |\n| 2 | 函式 | 封裝流程 |\n| 3 | 類別 | 組織資料與行為 |\n"
        let list = (1...30).map { "\($0). 第\($0)個步驟：確認輸入、處理資料、輸出結果\n" }.joined()
        for (name, text) in [("散文", prose), ("程式碼", code), ("表格", table), ("條列", list)] {
            var guardObj = LocalBridge.ThinkRepetitionGuard()
            XCTAssertFalse(guardObj.feed(text), "\(name)不應誤判為循環")
        }
    }

    func testRepetitionGuardShortLoopInCodeFenceUsesHigherThreshold() {
        var guardObj = LocalBridge.ThinkRepetitionGuard()
        XCTAssertFalse(guardObj.feed("```text\n" + String(repeating: shortLoopUnit, count: 12)), "程式碼圍欄內重複 12 次不觸發（門檻 30）")
        XCTAssertTrue(guardObj.feed(String(repeating: shortLoopUnit, count: 30)), "圍欄內重複夠多次仍要擋")
    }

    func testExternalBridgeAbortsOnShortLoopInReplyTextWithGenericMessage() throws {
        let dir = try makeTempDir("ext-text-loop-abort")
        let bridge = LocalBridge(session: UUID(), directory: dir.path, model: "ext:qwen4-35b-a3b-custom-qwen4-zhtw")
        defer { try? FileManager.default.removeItem(at: bridge.transcriptURL) }
        bridge.externalBaseURLProvider = { URL(string: "http://127.0.0.1:8080/v1") }
        bridge.ensureExternalServer = { _, done in done(nil); return UUID() }

        var sseCalls = 0
        let unit = shortLoopUnit
        bridge.sseFactory = { _, _, onEvent, onDone in
            sseCalls += 1
            onEvent(["choices": [["delta": ["content": "好的，我來處理。"]]]])
            for _ in 0..<15 {
                onEvent(["choices": [["delta": ["content": unit]]]])
            }
            onEvent(["choices": [["delta": ["content": "這段不應該出現"], "finish_reason": "stop"]]])
            onDone(nil)
            return nil
        }
        var emitted: [[String: Any]] = []
        bridge.emit = { emitted.append($0) }
        bridge.outgoing(["type": "user", "uuid": UUID().uuidString.lowercased(), "message": ["role": "user", "content": "寫一個函式"]])

        XCTAssertEqual(sseCalls, 1, "觸發後不得自動重試")
        let result = try XCTUnwrap(emitted.filter { $0["type"] as? String == "result" }.first)
        XCTAssertEqual(result["is_error"] as? Bool, true)
        XCTAssertEqual(result["result"] as? String, "Qwen 陷入重複，已停止；可以換個說法再問一次")
        let leaked = emitted.contains { event in
            guard event["type"] as? String == "stream_event", let inner = event["event"] as? [String: Any],
                  let delta = inner["delta"] as? [String: Any], let text = delta["text"] as? String else { return false }
            return text.contains("這段不應該出現")
        }
        XCTAssertFalse(leaked, "觸發後不應再接收後續內容")
    }

    // MARK: - LocalBridge 整合測試

    func testExternalBridgeAbortsOnRepetitionWithErrorAndSingleUserRecord() throws {
        let dir = try makeTempDir("ext-repetition-abort")
        let bridge = LocalBridge(session: UUID(), directory: dir.path, model: "ext:qwen4-35b-a3b-custom-qwen4-zhtw")
        defer { try? FileManager.default.removeItem(at: bridge.transcriptURL) }
        bridge.effort = "high"
        bridge.externalBaseURLProvider = { URL(string: "http://127.0.0.1:8080/v1") }
        bridge.ensureExternalServer = { _, done in done(nil); return UUID() }

        let para = makeRepeatedParagraph100()
        var sseCalls = 0
        bridge.sseFactory = { _, _, onEvent, onDone in
            sseCalls += 1
            for _ in 0..<4 {
                onEvent(["choices": [["delta": ["reasoning_content": para]]]])
            }
            // 觸發後即使還有後續內容或完成事件，也不應再處理
            onEvent(["choices": [["delta": ["content": "這段不應該出現"], "finish_reason": "stop"]]])
            onDone(nil)
            return nil
        }

        var emitted: [[String: Any]] = []
        bridge.emit = { emitted.append($0) }

        bridge.outgoing([
            "type": "user",
            "uuid": UUID().uuidString.lowercased(),
            "message": ["role": "user", "content": "請分析這份架構"]
        ])

        XCTAssertEqual(sseCalls, 1, "觸發重複偵測後不得自動重試")

        let results = emitted.filter { $0["type"] as? String == "result" }
        XCTAssertEqual(results.count, 1, "這一輪應以單一 result 事件結束")
        let resultEvent = try XCTUnwrap(results.first)
        XCTAssertEqual(resultEvent["is_error"] as? Bool, true)
        let errorMessage = try XCTUnwrap(resultEvent["result"] as? String)
        XCTAssertTrue(errorMessage.contains("陷入重複"), "錯誤訊息應含「陷入重複」，實際：\(errorMessage)")
        XCTAssertEqual(errorMessage, "Qwen 陷入重複，已停止；可以換個說法再問一次")

        // 後續正式回答不應再出現在畫面事件中
        let leakedText = emitted.contains { event in
            guard event["type"] as? String == "stream_event",
                  let inner = event["event"] as? [String: Any],
                  inner["type"] as? String == "content_block_delta",
                  let delta = inner["delta"] as? [String: Any],
                  delta["type"] as? String == "text_delta",
                  let text = delta["text"] as? String else { return false }
            return text.contains("這段不應該出現")
        }
        XCTAssertFalse(leakedText, "觸發後不應再接收後續內容")

        // 已串流出去的思考應保留在畫面與紀錄檔，且紀錄檔中只有原使用者訊息一則
        let rawTranscript = try String(contentsOf: bridge.transcriptURL, encoding: .utf8)
        let lines = rawTranscript.split(separator: "\n")
        let userLines = lines.filter { $0.contains("\"type\":\"user\"") }
        XCTAssertEqual(userLines.count, 1, "紀錄檔應只有原使用者訊息一則")
        XCTAssertTrue(rawTranscript.contains("先檢查系統架構裡的狀態同步流程"), "已串流出的思考內容應保留在紀錄檔")
    }

    func testExternalBridgeAbortsOnThinkTagRepetitionAndAlsoOnAnswerTextRepetition() throws {
        let dir = try makeTempDir("ext-think-tag-rep")
        let para = makeRepeatedParagraph100()

        // <think>…</think> 標籤內的重複思考應觸發
        let thinkBridge = LocalBridge(session: UUID(), directory: dir.path, model: "ext:qwen4-35b-a3b-custom-qwen4-zhtw")
        defer { try? FileManager.default.removeItem(at: thinkBridge.transcriptURL) }
        thinkBridge.effort = "high"
        thinkBridge.externalBaseURLProvider = { URL(string: "http://127.0.0.1:8080/v1") }
        thinkBridge.ensureExternalServer = { _, done in done(nil); return UUID() }
        thinkBridge.sseFactory = { _, _, onEvent, onDone in
            onEvent(["choices": [["delta": ["content": "<think>" + String(repeating: para, count: 3)]]]])
            onEvent(["choices": [["delta": ["content": "</think>\n不該出現"], "finish_reason": "stop"]]])
            onDone(nil)
            return nil
        }
        var thinkEmitted: [[String: Any]] = []
        thinkBridge.emit = { thinkEmitted.append($0) }
        thinkBridge.outgoing([
            "type": "user",
            "uuid": UUID().uuidString.lowercased(),
            "message": ["role": "user", "content": "測試 think tag 重複"]
        ])
        let thinkResult = try XCTUnwrap(thinkEmitted.first { $0["type"] as? String == "result" })
        XCTAssertEqual(thinkResult["is_error"] as? Bool, true)
        XCTAssertTrue((thinkResult["result"] as? String)?.contains("陷入重複") == true)

        // 正式回答（text）重複也要觸發（00.09.50 起正文也偵測；之前只看思考段）
        let textBridge = LocalBridge(session: UUID(), directory: dir.path, model: "ext:qwen4-35b-a3b-custom-qwen4-zhtw")
        defer { try? FileManager.default.removeItem(at: textBridge.transcriptURL) }
        textBridge.effort = "low"
        textBridge.externalBaseURLProvider = { URL(string: "http://127.0.0.1:8080/v1") }
        textBridge.ensureExternalServer = { _, done in done(nil); return UUID() }
        textBridge.sseFactory = { _, _, onEvent, onDone in
            onEvent(["choices": [["delta": ["content": String(repeating: para, count: 4)], "finish_reason": "stop"]]])
            onDone(nil)
            return nil
        }
        var textEmitted: [[String: Any]] = []
        textBridge.emit = { textEmitted.append($0) }
        textBridge.outgoing([
            "type": "user",
            "uuid": UUID().uuidString.lowercased(),
            "message": ["role": "user", "content": "測試正式回答也偵測"]
        ])
        let textResult = try XCTUnwrap(textEmitted.first { $0["type"] as? String == "result" })
        XCTAssertEqual(textResult["is_error"] as? Bool, true, "正式回答（text）重複 4 次也應中止")
        XCTAssertEqual(textResult["result"] as? String, "Qwen 陷入重複，已停止；可以換個說法再問一次")
    }

}
