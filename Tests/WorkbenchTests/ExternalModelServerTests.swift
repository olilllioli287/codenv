import XCTest
@testable import Workbench

final class ExternalModelServerTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String = "ext-server-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: - /models 解析（含三種 context_length 欄位備援）

    func testParseModelsSupportsAllContextLengthFallbacksAndDeduplicates() throws {
        let json = #"""
        {
          "object": "list",
          "data": [
            {
              "id": "qwen4-35b-a3b-custom-qwen4-zhtw",
              "object": "model",
              "owned_by": "strata",
              "context_length": 32768,
              "max_context_length": 16384,
              "limit": { "context": 8192, "output": 32760 }
            },
            {
              "id": "model-max-context",
              "max_context_length": 65536,
              "limit": { "context": 4096 }
            },
            {
              "id": "model-limit-context",
              "limit": { "context": 16384, "output": 4096 }
            },
            {
              "id": "model-no-context"
            },
            {
              "id": "qwen4-35b-a3b-custom-qwen4-zhtw",
              "context_length": 99999
            }
          ]
        }
        """#
        let parsed = try XCTUnwrap(ExternalModelServer.parseModels(Data(json.utf8)))
        XCTAssertEqual(parsed.map(\.rawID), [
            "qwen4-35b-a3b-custom-qwen4-zhtw",
            "model-max-context",
            "model-limit-context",
            "model-no-context",
        ])
        XCTAssertEqual(parsed[0].catalogID, "ext:qwen4-35b-a3b-custom-qwen4-zhtw")
        XCTAssertEqual(parsed[0].contextLength, 32768, "優先取 context_length")
        XCTAssertEqual(parsed[0].ownedBy, "strata")
        XCTAssertEqual(parsed[1].contextLength, 65536, "次取 max_context_length")
        XCTAssertEqual(parsed[2].contextLength, 16384, "備援取 limit.context")
        XCTAssertNil(parsed[3].contextLength)
    }

    // MARK: - 連不上回「沒在跑」不丟錯且寫 EventLog 一行

    func testOfflineServerReturnsOfflineWithoutErrorAndLogsOnce() {
        var logs: [(String, String)] = []
        let server = ExternalModelServer(
            baseURLProvider: { "http://127.0.0.1:8080/v1" },
            fetcher: { _ in .failure("Connection refused") },
            log: { logs.append(($0, $1)) },
            notify: {}
        )

        server.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_000_000))

        XCTAssertEqual(server.status, .offline)
        XCTAssertTrue(server.models.isEmpty)
        XCTAssertEqual(logs.count, 1)
        XCTAssertEqual(logs.first?.0, "外部模型")
        XCTAssertTrue(logs.first?.1.contains("沒在跑") == true)
    }

    // MARK: - Loopback 嚴格驗證與非法位址不送請求

    func testLoopbackValidationAllowsOnlyStrictLoopbackHTTP() {
        // 合法（由驗證過的 URLComponents 重組 URL，正規化 scheme／host 並去掉尾端 /）
        if case .success(let u1) = ExternalModelServer.validateLoopbackBaseURL("http://127.0.0.1:8080/v1") {
            XCTAssertEqual(u1.absoluteString, "http://127.0.0.1:8080/v1")
        } else {
            XCTFail("http://127.0.0.1:8080/v1 應通過驗證")
        }
        if case .success(let u2) = ExternalModelServer.validateLoopbackBaseURL("http://[::1]:8080/v1/") {
            XCTAssertEqual(u2.absoluteString, "http://[::1]:8080/v1")
        } else {
            XCTFail("http://[::1]:8080/v1/ 應通過驗證")
        }
        if case .success(let u3) = ExternalModelServer.validateLoopbackBaseURL("HTTP://LOCALHOST:8080/v1/") {
            XCTAssertEqual(u3.absoluteString, "http://localhost:8080/v1")
        } else {
            XCTFail("HTTP://LOCALHOST:8080/v1/ 應通過驗證並重組正規化 URL")
        }

        // 不合法（繞過、非本機、反斜線、內部空白）
        let rejected = [
            "http://127.0.0.1.evil.com",
            "http://127.0.0.1.evil.com:8080/v1",
            "http://127.0.0.1@evil.com",
            "http://127.0.0.1@evil.com:8080/v1",
            "http://user:pass@127.0.0.1:8080/v1",
            "https://127.0.0.1:8080/v1",
            "https://localhost:8080/v1",
            "http://example.com",
            "http://example.com/v1",
            "http://0.0.0.0:8080/v1",
            "http://127.0.0.1\\@evil.com:8080/v1",
            "http://127.0.0.1:8080/v1\\evil",
            "http://127.0.0.1 :8080/v1",
            "http://127.0.0.1:8080/v 1",
            "http://127.0.0.1:8080/v1\tfoo",
            "",
        ]
        for raw in rejected {
            XCTAssertNotNil(ExternalModelServer.addressProblem(raw), "應拒絕位址：\(raw)")
        }
    }

    func testInvalidAddressNeverSendsHTTPRequest() {
        var fetchCalled = false
        let server = ExternalModelServer(
            baseURLProvider: { "http://127.0.0.1.evil.com:8080/v1" },
            fetcher: { _ in
                fetchCalled = true
                return .success(statusCode: 200, data: Data())
            },
            log: { _, _ in },
            notify: {}
        )

        server.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_000_000))

        XCTAssertFalse(fetchCalled, "非法位址不可送出任何請求")
        if case .invalidAddress = server.status {
            // ok
        } else {
            XCTFail("預期 status 為 .invalidAddress，實際為 \(server.status)")
        }
    }

    // MARK: - Redirect 被拒與禁用系統代理

    func testRedirectRejectedAndProxyDisabled() throws {
        // 使用實際 `/models` 偵測路徑建立 URLSession 的函式，而非手建 session
        let session = ExternalModelServer.makeProbeURLSession(timeout: 2)
        defer { session.invalidateAndCancel() }

        XCTAssertNotNil(session.configuration.connectionProxyDictionary)
        XCTAssertTrue(session.configuration.connectionProxyDictionary?.isEmpty == true, "外部伺服器 URLSession 不可走系統代理")
        XCTAssertTrue(session.delegate is ExternalServerNoRedirectDelegate, "偵測路徑必須掛載 ExternalServerNoRedirectDelegate")

        let delegate = try XCTUnwrap(session.delegate as? URLSessionTaskDelegate)
        let originalURL = try XCTUnwrap(URL(string: "http://127.0.0.1:8080/v1/models"))
        let redirectURL = try XCTUnwrap(URL(string: "http://evil.example.com/steal"))
        let task = session.dataTask(with: originalURL)
        let response = try XCTUnwrap(HTTPURLResponse(url: originalURL, statusCode: 302, httpVersion: nil, headerFields: ["Location": redirectURL.absoluteString]))

        var redirectedRequest: URLRequest? = URLRequest(url: redirectURL)
        let exp = expectation(description: "redirect delegate invoked")
        delegate.urlSession?(session, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: redirectURL)) { req in
            redirectedRequest = req
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2)
        XCTAssertNil(redirectedRequest, "偵測路徑 URLSession 的 delegate 必須拒絕所有 redirect")
    }

    func testSSERejectsRedirectsAndDisablesProxyForExternalModel() throws {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:8080/v1/chat/completions"))
        let redirectURL = try XCTUnwrap(URL(string: "http://evil.example.com/steal"))
        var req = URLRequest(url: endpoint)
        req.timeoutInterval = 30

        let extSSE = SSE(req, noProxyAndNoRedirect: true, startImmediately: false, onEvent: { _ in }, onDone: { _ in })
        defer { extSSE.cancel() }

        let session = extSSE.sessionForTest
        let task = try XCTUnwrap(extSSE.taskForTest)
        XCTAssertNotNil(session.configuration.connectionProxyDictionary)
        XCTAssertTrue(session.configuration.connectionProxyDictionary?.isEmpty == true, "外部模型 SSE 不可走系統代理")
        XCTAssertTrue(session.delegate === extSSE, "SSE 必須使用自身作為 URLSessionDelegate")

        let response = try XCTUnwrap(HTTPURLResponse(url: endpoint, statusCode: 302, httpVersion: nil, headerFields: ["Location": redirectURL.absoluteString]))
        let redirectReq = URLRequest(url: redirectURL)

        var extRedirectResult: URLRequest? = redirectReq
        let extExp = expectation(description: "SSE external redirect rejected")
        let delegate = try XCTUnwrap(session.delegate as? URLSessionTaskDelegate)
        delegate.urlSession?(session, task: task, willPerformHTTPRedirection: response, newRequest: redirectReq) { result in
            extRedirectResult = result
            extExp.fulfill()
        }
        wait(for: [extExp], timeout: 2)
        XCTAssertNil(extRedirectResult, "noProxyAndNoRedirect 為 true 時，SSE 必須拒絕 redirect")

        // 對照：非外部模型（noProxyAndNoRedirect = false）保留原本放行行為
        let localSSE = SSE(req, noProxyAndNoRedirect: false, startImmediately: false, onEvent: { _ in }, onDone: { _ in })
        defer { localSSE.cancel() }
        let localSession = localSSE.sessionForTest
        let localTask = try XCTUnwrap(localSSE.taskForTest)
        let localDelegate = try XCTUnwrap(localSession.delegate as? URLSessionTaskDelegate)
        var localRedirectResult: URLRequest?
        let localExp = expectation(description: "SSE local redirect allowed")
        localDelegate.urlSession?(localSession, task: localTask, willPerformHTTPRedirection: response, newRequest: redirectReq) { result in
            localRedirectResult = result
            localExp.fulfill()
        }
        wait(for: [localExp], timeout: 2)
        XCTAssertEqual(localRedirectResult?.url, redirectURL)
    }

    // MARK: - context_length 傳進 LocalCompact.threshold（80%）

    func testContextLengthFeedsLocalCompactThresholdAt80Percent() {
        let payload = #"{"object":"list","data":[{"id":"qwen4-35b-a3b-custom-qwen4-zhtw","context_length":32768}]}"#
        let server = ExternalModelServer(
            baseURLProvider: { "http://127.0.0.1:8080/v1" },
            fetcher: { _ in .success(statusCode: 200, data: Data(payload.utf8)) },
            log: { _, _ in },
            notify: {}
        )
        server.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_000_000))

        let extID = "ext:qwen4-35b-a3b-custom-qwen4-zhtw"
        XCTAssertEqual(LocalCompact.contextWindow(extID, externalServer: server), 32768)
        XCTAssertEqual(LocalCompact.threshold(model: extID, want: 400_000, externalServer: server), 32768 / 10 * 8)
        // 若使用者設定比 80% 更小，取較小值
        XCTAssertEqual(LocalCompact.threshold(model: extID, want: 10_000, externalServer: server), 10_000)
    }

    func testContextLengthBoundaryValuesAndExternalFallbackThreshold() {
        let payload = """
        {
          "object": "list",
          "data": [
            { "id": "ctx-1", "context_length": 1 },
            { "id": "ctx-2047", "context_length": 2047 },
            { "id": "ctx-2048", "context_length": 2048 },
            { "id": "ctx-10m", "context_length": 10000000 },
            { "id": "ctx-10m-plus-1", "context_length": 10000001 },
            { "id": "ctx-int-max", "context_length": \(Int.max) },
            { "id": "ctx-missing" }
          ]
        }
        """
        let server = ExternalModelServer(
            baseURLProvider: { "http://127.0.0.1:8080/v1" },
            fetcher: { _ in .success(statusCode: 200, data: Data(payload.utf8)) },
            log: { _, _ in },
            notify: {}
        )
        server.refreshSync(isLaunch: true, now: Date(timeIntervalSince1970: 1_800_000_000))

        XCTAssertNil(LocalCompact.contextWindow("ext:ctx-1", externalServer: server))
        XCTAssertNil(LocalCompact.contextWindow("ext:ctx-2047", externalServer: server))
        XCTAssertEqual(LocalCompact.contextWindow("ext:ctx-2048", externalServer: server), 2048)
        XCTAssertEqual(LocalCompact.contextWindow("ext:ctx-10m", externalServer: server), 10_000_000)
        XCTAssertNil(LocalCompact.contextWindow("ext:ctx-10m-plus-1", externalServer: server))
        XCTAssertNil(LocalCompact.contextWindow("ext:ctx-int-max", externalServer: server))
        XCTAssertNil(LocalCompact.contextWindow("ext:ctx-missing", externalServer: server))

        // 有效邊界走 w / 10 * 8
        XCTAssertEqual(LocalCompact.threshold(model: "ext:ctx-2048", want: 400_000, externalServer: server), 2048 / 10 * 8)
        XCTAssertEqual(LocalCompact.threshold(model: "ext:ctx-10m", want: 9_000_000, externalServer: server), 10_000_000 / 10 * 8)

        // 取不到或超出範圍時，外部模型退回 min(want, 24_000)
        for id in ["ext:ctx-1", "ext:ctx-2047", "ext:ctx-10m-plus-1", "ext:ctx-int-max", "ext:ctx-missing"] {
            let highWant = LocalCompact.threshold(model: id, want: 400_000, externalServer: server)
            XCTAssertEqual(highWant, 24_000, "\(id) 取不到 context 時門檻應退回 24_000")
            XCTAssertLessThanOrEqual(highWant, 24_000)

            let lowWant = LocalCompact.threshold(model: id, want: 10_000, externalServer: server)
            XCTAssertEqual(lowWant, 10_000, "\(id) 使用者設定小於 24_000 時應取較小值")
            XCTAssertLessThanOrEqual(lowWant, 24_000)
        }
    }

    // MARK: - 送出外部模型不呼叫 mlx ensure、帶 tools、顯示層套 S2T、紀錄留原文

    func testExternalModelSkipsMlxEnsureSendsToolsAndAppliesS2TOnlyToDisplay() throws {
        let dir = try makeTempDir("ext-bridge")
        let bridge = LocalBridge(session: UUID(), directory: dir.path, model: "ext:qwen4-35b-a3b-custom-qwen4-zhtw")
        defer { try? FileManager.default.removeItem(at: bridge.transcriptURL) }

        let biasFile = dir.appendingPathComponent("zhtw-bias.json")
        try #"{"5": 3, "6": -6}"#.write(to: biasFile, atomically: true, encoding: .utf8)
        let savedBiasPath = LocalBridge.testLogitBiasPath
        LocalBridge.testLogitBiasPath = biasFile.path
        defer { LocalBridge.testLogitBiasPath = savedBiasPath }

        // 這條測的是字表退回路徑：先在送出前隔離 opencc，避免 A2 背景預熱跑真 opencc 把「软件」寫成「軟體」進快取
        let savedOverride = S2T.testOpenCCExecutableOverride
        S2T.testOpenCCExecutableOverride = "/nonexistent/opencc"
        S2T.clearOpenCCCache()
        defer {
            S2T.openCC.drainPrewarmForTest()
            S2T.testOpenCCExecutableOverride = savedOverride
            S2T.clearOpenCCCache()
        }

        var ensureCalls = 0
        bridge.ensureLocalServer = { _, done in
            ensureCalls += 1
            done("should not be called")
        }
        bridge.externalBaseURLProvider = { URL(string: "http://127.0.0.1:8080/v1") }
        bridge.ensureExternalServer = { _, done in done(nil); return UUID() }

        var capturedRequest: URLRequest?
        var capturedNoProxyFlag = false
        bridge.sseFactory = { request, noProxyAndNoRedirect, onEvent, onDone in
            capturedRequest = request
            capturedNoProxyFlag = noProxyAndNoRedirect
            onEvent([
                "choices": [[
                    "delta": ["reasoning_content": "先检查这个问题"]
                ]]
            ])
            onEvent([
                "choices": [[
                    "delta": ["content": "这是软件测试，皇后与白术原样"],
                    "finish_reason": "stop"
                ]],
                "usage": ["prompt_tokens": 100, "completion_tokens": 20]
            ])
            onDone(nil)
            return nil
        }

        var emitted: [[String: Any]] = []
        bridge.emit = { emitted.append($0) }

        bridge.outgoing([
            "type": "user",
            "uuid": UUID().uuidString.lowercased(),
            "message": ["role": "user", "content": "你好"]
        ])

        XCTAssertEqual(ensureCalls, 0, "外部模型不得呼叫 mlx 的 LocalServer.ensure")
        XCTAssertTrue(capturedNoProxyFlag, "外部模型 SSE 必須啟用 noProxyAndNoRedirect")
        XCTAssertEqual(capturedRequest?.url?.absoluteString, "http://127.0.0.1:8080/v1/chat/completions")

        let reqBody = try XCTUnwrap(capturedRequest?.httpBody)
        let reqJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: reqBody) as? [String: Any])
        XCTAssertEqual(reqJSON["model"] as? String, "qwen4-35b-a3b-custom-qwen4-zhtw", "送給外部伺服器的 model 應去掉 ext: 前綴")
        let sentTools = try XCTUnwrap(reqJSON["tools"] as? [[String: Any]], "外部模型請求應帶 tools")
        let sentToolNames = sentTools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        XCTAssertEqual(sentToolNames, ["Read", "Write", "Edit", "Bash"], "外部模型預設應提供 Read／Write／Edit／Bash 四個工具")
        let sentBias = reqJSON["logit_bias"] as? [String: Double]
        XCTAssertEqual(sentBias?["5"], 3, "外部 Qwen 請求要附繁體偏好 logit_bias")
        XCTAssertEqual(sentBias?["6"], -6)

        // 驗證畫面（emit）收到繁體轉換後的 thinking 與 text
        var thinkingDeltas = ""
        var textDeltas = ""
        for event in emitted {
            guard event["type"] as? String == "stream_event",
                  let inner = event["event"] as? [String: Any],
                  inner["type"] as? String == "content_block_delta",
                  let delta = inner["delta"] as? [String: Any] else { continue }
            if delta["type"] as? String == "thinking_delta", let s = delta["thinking"] as? String { thinkingDeltas += s }
            if delta["type"] as? String == "text_delta", let s = delta["text"] as? String { textDeltas += s }
        }
        XCTAssertEqual(thinkingDeltas, "先檢查這個問題")
        XCTAssertEqual(textDeltas, "這是軟件測試，皇后與白术原樣")

        // 驗證 LocalBridge 內存 messages 保留模型原始輸出（未簡轉繁）
        let lastAssistant = bridge.storedMessagesForTest.last { ($0["role"] as? String) == "assistant" }
        XCTAssertEqual(lastAssistant?["content"] as? String, "这是软件测试，皇后与白术原样")

        // 驗證寫入磁碟的紀錄檔保留模型原始輸出（未簡轉繁）
        let rawTranscript = try String(contentsOf: bridge.transcriptURL, encoding: .utf8)
        XCTAssertTrue(rawTranscript.contains("先检查这个问题"), "紀錄檔思考段應保留原文")
        XCTAssertTrue(rawTranscript.contains("这是软件测试，皇后与白术原样"), "紀錄檔回答應保留原文")
        XCTAssertFalse(rawTranscript.contains("這是軟件測試"), "紀錄檔不應寫入簡轉繁後的文字")

        // 重開載入歷史時顯示層套用 S2T（已於上方隔離 opencc 測字表退回）
        let assistantLines = rawTranscript.split(separator: "\n").map(String.init).filter { $0.contains("\"type\":\"assistant\"") }
        let displayed = assistantLines.map { ChatPane.applyDisplayS2TIfNeeded($0, enabled: true) }.joined(separator: "\n")
        XCTAssertTrue(displayed.contains("先檢查這個問題"))
        XCTAssertTrue(displayed.contains("這是軟件測試"))
    }

    // MARK: - 思考段兩種格式解析（reasoning_content／reasoning 與 <think>…</think>）

    func testThinkStreamParserHandlesThinkTagsAcrossChunkBoundaries() {
        var parser = LocalBridge.ThinkStreamParser()
        var thinking = ""
        var text = ""
        let chunks = ["\n<thi", "nk>先想", "一下</thi", "nk>\n正式", "回答"]
        for c in chunks {
            parser.feedContent(c) { kind, piece in
                if kind == "thinking" { thinking += piece }
                else if kind == "text" { text += piece }
            }
        }
        parser.finish { kind, piece in
            if kind == "thinking" { thinking += piece }
            else if kind == "text" { text += piece }
        }
        XCTAssertEqual(thinking, "先想一下")
        XCTAssertEqual(text, "正式回答")
    }

    func testExternalBridgeFoldsThinkTagFormatIntoThinkingChunks() throws {
        let dir = try makeTempDir("ext-think-tag")
        let bridge = LocalBridge(session: UUID(), directory: dir.path, model: "ext:qwen4-zhtw")
        defer { try? FileManager.default.removeItem(at: bridge.transcriptURL) }

        bridge.externalBaseURLProvider = { URL(string: "http://127.0.0.1:8080/v1") }
        bridge.ensureExternalServer = { _, done in done(nil); return UUID() }
        bridge.sseFactory = { _, _, onEvent, onDone in
            onEvent(["choices": [["delta": ["content": "<thi"]]]])
            onEvent(["choices": [["delta": ["content": "nk>检查"]]]])
            onEvent(["choices": [["delta": ["content": "流程</think>\n测试正确"], "finish_reason": "stop"]]])
            onDone(nil)
            return nil
        }

        var thinking = ""
        var text = ""
        bridge.emit = { event in
            guard event["type"] as? String == "stream_event",
                  let inner = event["event"] as? [String: Any],
                  inner["type"] as? String == "content_block_delta",
                  let delta = inner["delta"] as? [String: Any] else { return }
            if delta["type"] as? String == "thinking_delta", let s = delta["thinking"] as? String { thinking += s }
            if delta["type"] as? String == "text_delta", let s = delta["text"] as? String { text += s }
        }

        bridge.outgoing([
            "type": "user",
            "uuid": UUID().uuidString.lowercased(),
            "message": ["role": "user", "content": "hi"]
        ])

        XCTAssertEqual(thinking, "檢查流程")
        XCTAssertEqual(text, "測試正確")
    }

    // MARK: - 已下架判斷與 24 小時節流

    func testDeprecatedExternalModelAnd24HourThrottle() {
        var payload = #"{"data":[{"id":"model-a","context_length":32768}]}"#
        var fetchCalls = 0
        let server = ExternalModelServer(
            baseURLProvider: { "http://127.0.0.1:8080/v1" },
            fetcher: { _ in
                fetchCalls += 1
                return .success(statusCode: 200, data: Data(payload.utf8))
            },
            log: { _, _ in },
            notify: {}
        )

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        // 首次偵測前不誤標已下架
        XCTAssertFalse(server.isDeprecated("ext:model-a"))

        server.refreshSync(isLaunch: true, now: t0)
        XCTAssertEqual(fetchCalls, 1)
        XCTAssertFalse(server.isDeprecated("ext:model-a"))
        XCTAssertTrue(server.isDeprecated("ext:model-b"))

        // 未滿 24 小時非強制不重跑
        server.refreshSync(isLaunch: false, force: false, now: t0.addingTimeInterval(12 * 3600))
        XCTAssertEqual(fetchCalls, 1)

        // 伺服器改載 model-b，滿 24 小時後重跑 → model-a 標已下架
        payload = #"{"data":[{"id":"model-b","context_length":16384}]}"#
        server.refreshSync(isLaunch: false, force: false, now: t0.addingTimeInterval(24 * 3600))
        XCTAssertEqual(fetchCalls, 2)
        XCTAssertTrue(server.isDeprecated("ext:model-a"))
        XCTAssertFalse(server.isDeprecated("ext:model-b"))
    }

    func testOfflineDoesNotMarkDeprecatedAndPreservesLastKnownModels() {
        var result: ExternalModelServer.FetchResult = .success(
            statusCode: 200,
            data: Data(#"{"data":[{"id":"model-a","context_length":32768}]}"#.utf8)
        )
        let server = ExternalModelServer(
            baseURLProvider: { "http://127.0.0.1:8080/v1" },
            fetcher: { _ in result },
            log: { _, _ in },
            notify: {}
        )

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        // 首次成功取得 model-a
        server.refreshSync(isLaunch: true, now: t0)
        XCTAssertEqual(server.status, .running)
        XCTAssertEqual(server.models.map(\.rawID), ["model-a"])
        XCTAssertFalse(server.isDeprecated("ext:model-a"))
        XCTAssertTrue(server.isDeprecated("ext:model-b"))

        // 之後偵測逾時／offline：狀態改 offline、保留上次成功清單、且任何模型都不誤標已下架
        result = .failure("逾時 2 秒")
        server.refreshSync(isLaunch: false, force: true, now: t0.addingTimeInterval(60))
        XCTAssertEqual(server.status, .offline)
        XCTAssertEqual(server.models.map(\.rawID), ["model-a"], "偵測失敗時應保留上次成功的模型清單")
        XCTAssertFalse(server.isDeprecated("ext:model-a"), "offline 時不可將已選模型誤標為已下架")
        XCTAssertFalse(server.isDeprecated("ext:model-b"), "offline 時一律不算已下架")

        // 下次成功回傳只有 model-b：覆寫清單，model-a 才算已下架
        result = .success(
            statusCode: 200,
            data: Data(#"{"data":[{"id":"model-b","context_length":16384}]}"#.utf8)
        )
        server.refreshSync(isLaunch: false, force: true, now: t0.addingTimeInterval(120))
        XCTAssertEqual(server.status, .running)
        XCTAssertEqual(server.models.map(\.rawID), ["model-b"])
        XCTAssertTrue(server.isDeprecated("ext:model-a"))
        XCTAssertFalse(server.isDeprecated("ext:model-b"))
    }

    // MARK: - 外部模型預設系統提示（只在送出請求插入，不進歷史與紀錄，不影響 mlx）

    func testExternalModelDefaultSystemPromptOnlyInOutgoingRequestAndNotForMlx() throws {
        let baseSystemPrompt = LocalBridge.externalDefaultSystemPrompt
        XCTAssertEqual(baseSystemPrompt, "請一律使用台灣繁體中文回答。")
        let dir = try makeTempDir("ext-system-prompt")
        let expectedSystemPrompt = baseSystemPrompt
            + "\n工作資料夾：" + dir.path
            + "。需要看檔案或執行指令時，用提供的工具（路徑用絕對路徑），不要叫使用者貼檔案。"
        let extBridge = LocalBridge(session: UUID(), directory: dir.path, model: "ext:qwen4-35b-a3b-custom-qwen4-zhtw")
        defer { try? FileManager.default.removeItem(at: extBridge.transcriptURL) }

        extBridge.externalBaseURLProvider = { URL(string: "http://127.0.0.1:8080/v1") }
        extBridge.ensureExternalServer = { _, done in done(nil); return UUID() }
        var extRequests: [[[String: Any]]] = []
        var replyIndex = 0
        extBridge.sseFactory = { request, _, onEvent, onDone in
            if let body = request.httpBody,
               let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
               let msgs = json["messages"] as? [[String: Any]] {
                extRequests.append(msgs)
            }
            replyIndex += 1
            onEvent([
                "choices": [[
                    "delta": ["content": "第 \(replyIndex) 輪回覆"],
                    "finish_reason": "stop"
                ]],
                "usage": ["prompt_tokens": 50, "completion_tokens": 10]
            ])
            onDone(nil)
            return nil
        }

        // 第一輪對話
        extBridge.outgoing([
            "type": "user",
            "uuid": UUID().uuidString.lowercased(),
            "message": ["role": "user", "content": "第一輪問題"]
        ])
        // 第二輪對話
        extBridge.outgoing([
            "type": "user",
            "uuid": UUID().uuidString.lowercased(),
            "message": ["role": "user", "content": "第二輪問題"]
        ])

        XCTAssertEqual(extRequests.count, 2, "兩輪對話應攔截到兩次請求")

        let firstSent = try XCTUnwrap(extRequests.first)
        XCTAssertEqual(firstSent.first?["role"] as? String, "system")
        XCTAssertEqual(firstSent.first?["content"] as? String, expectedSystemPrompt)
        XCTAssertEqual(firstSent.filter { ($0["role"] as? String) == "system" }.count, 1)

        let secondSent = try XCTUnwrap(extRequests.last)
        XCTAssertEqual(secondSent.first?["role"] as? String, "system")
        XCTAssertEqual(secondSent.first?["content"] as? String, expectedSystemPrompt)
        XCTAssertEqual(secondSent.filter { ($0["role"] as? String) == "system" }.count, 1, "兩輪對話後仍只應有一則 system 訊息")
        XCTAssertEqual(secondSent.count, 4, "第二輪送出的 messages 應為 [system, user1, assistant1, user2]")

        // messages 歷史陣列不得含 system 角色或該系統提示字串
        XCTAssertFalse(extBridge.storedMessagesForTest.contains { ($0["role"] as? String) == "system" })
        let storedJSON = String(decoding: try JSONSerialization.data(withJSONObject: extBridge.storedMessagesForTest), as: UTF8.self)
        XCTAssertFalse(storedJSON.contains(baseSystemPrompt), "messages 歷史陣列不得存進外部預設系統提示")
        XCTAssertFalse(storedJSON.contains(expectedSystemPrompt), "messages 歷史陣列不得存進外部系統提示")

        // 紀錄檔不得含該系統提示字串
        let rawTranscript = try String(contentsOf: extBridge.transcriptURL, encoding: .utf8)
        XCTAssertFalse(rawTranscript.contains(baseSystemPrompt), "紀錄檔不得寫入外部預設系統提示")
        XCTAssertFalse(rawTranscript.contains(expectedSystemPrompt), "紀錄檔不得寫入外部系統提示")

        // 對照：mlx 本機模型路徑不受影響，送出的 messages 不含該外部預設系統提示
        let mlxBridge = LocalBridge(session: UUID(), directory: dir.path, model: LocalBridge.defaultModelID)
        defer { try? FileManager.default.removeItem(at: mlxBridge.transcriptURL) }

        mlxBridge.ensureLocalServer = { _, done in done(nil) }
        var mlxSentMessages: [[String: Any]]?
        mlxBridge.sseFactory = { request, _, onEvent, onDone in
            if let body = request.httpBody,
               let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
               let msgs = json["messages"] as? [[String: Any]] {
                mlxSentMessages = msgs
            }
            onEvent([
                "choices": [[
                    "delta": ["content": "MLX 回覆"],
                    "finish_reason": "stop"
                ]],
                "usage": ["prompt_tokens": 50, "completion_tokens": 10]
            ])
            onDone(nil)
            return nil
        }

        mlxBridge.outgoing([
            "type": "user",
            "uuid": UUID().uuidString.lowercased(),
            "message": ["role": "user", "content": "你好"]
        ])

        let mlxMsgs = try XCTUnwrap(mlxSentMessages)
        XCTAssertFalse(
            mlxMsgs.contains { ($0["content"] as? String)?.contains(baseSystemPrompt) == true },
            "mlx 路徑送出的 messages 不應包含外部模型預設系統提示"
        )
    }

    // MARK: - 外部模型短名（00.09.51）

    func testExternalModelShortDisplayNames() {
        XCTAssertEqual(ExternalModelServer.shortDisplayName(rawID: "qwen4-35b-a3b-custom-qwen4-zhtw"), "Qwen4 繁中")
        XCTAssertEqual(ExternalModelServer.shortDisplayName(rawID: "qwen4-35b-a3b-custom-other"), "Qwen4 35B")
        XCTAssertEqual(ExternalModelServer.shortDisplayName(rawID: "llama-3-8b-instruct"), "Llama 3")
        XCTAssertEqual(ExternalModelServer.shortDisplayName(rawID: "gemma-2b"), "Gemma 2B")
        XCTAssertEqual(ExternalModelServer.shortDisplayName(rawID: "solo"), "Solo")
        XCTAssertEqual(ExternalModelServer.shortDisplayName(rawID: ""), "")
    }

    func testExternalModelShortNameOnlyChangesDisplayNotIdentity() {
        let m = ExternalServerModel(rawID: "qwen4-35b-a3b-custom-qwen4-zhtw", contextLength: 32768, ownedBy: nil)
        XCTAssertEqual(m.displayName, "Qwen4 繁中")
        XCTAssertEqual(m.catalogID, "ext:qwen4-35b-a3b-custom-qwen4-zhtw", "識別不能變（state.json 存的是 local:mlx:ext:<rawID>）")
        XCTAssertEqual(ExternalModelServer.rawModelID(from: m.catalogID), "qwen4-35b-a3b-custom-qwen4-zhtw")
        XCTAssertEqual(LocalBridge.info("ext:qwen4-35b-a3b-custom-qwen4-zhtw").name, "Qwen4 繁中")
        XCTAssertEqual(LocalBridge.info("ext:qwen4-35b-a3b-custom-qwen4-zhtw").id, "ext:qwen4-35b-a3b-custom-qwen4-zhtw")
    }
}
