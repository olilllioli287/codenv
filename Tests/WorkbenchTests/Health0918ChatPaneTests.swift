import AppKit
import Foundation
import WebKit
import XCTest
@testable import Workbench

final class Health0918ChatPaneTests: XCTestCase {
    private final class JSCapture {
        var scripts: [String] = []
    }

    override func setUp() {
        super.setUp()
        EventLog.testSink = { _, _ in }
    }

    override func tearDown() {
        EventLog.testSink = nil
        super.tearDown()
    }

    private func makeTempDir(prefix: String) throws -> URL {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let dir = base.appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeTestTheme() -> Theme {
        Theme(
            font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
            boldFont: NSFont.monospacedSystemFont(ofSize: 14, weight: .bold),
            lineSpacing: 1,
            light: Theme.defaultLight,
            dark: Theme.defaultDark
        )
    }

    @MainActor
    private func makeIsolatedPane(
        directory: String,
        configureSession: ((ChatSession) -> Void)? = nil
    ) -> (pane: ChatPane, session: ChatSession, js: JSCapture) {
        _ = NSApplication.shared
        let session = ChatSession(claudeSession: UUID(), directory: directory)
        configureSession?(session)
        let pane = ChatPane(session: session, theme: makeTestTheme())
        let capture = JSCapture()
        pane.loadWebPageForTest = { _, _, _ in }
        pane.reloadWebViewForTest = { _ in }
        pane.jsEvaluatorForTest = { code in capture.scripts.append(code) }
        pane.bangLoadHandler = { _ in [] }
        pane.bangSaveHandler = { _, _ in }
        pane.persistOwnActivityHandler = { _, _ in }
        return (pane, session, capture)
    }

    private func jsonLine(_ obj: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    @MainActor
    private func drainOlderLoads(_ pane: ChatPane) {
        for _ in 0..<3 {
            pane.drainOlderQueueForTest()
            let exp = expectation(description: "drain main after olderQueue")
            DispatchQueue.main.async { exp.fulfill() }
            wait(for: [exp], timeout: 2)
        }
    }

    private func parsePrependedItems(from scripts: [String]) throws -> [[String: Any]] {
        var items: [[String: Any]] = []
        let prefix = "wb.historyPrepend("
        for script in scripts where script.hasPrefix(prefix) {
            let body = String(script.dropFirst(prefix.count))
            let arrayJSON: String
            if body.hasSuffix(", true)") {
                arrayJSON = String(body.dropLast(", true)".count))
            } else if body.hasSuffix(", false)") {
                arrayJSON = String(body.dropLast(", false)".count))
            } else {
                XCTFail("未預期的 wb.historyPrepend 格式：\(script.prefix(80))")
                continue
            }
            let data = Data(arrayJSON.utf8)
            let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
            items.append(contentsOf: parsed)
        }
        return items
    }

    // MARK: - 9. 網頁開啟期間收到的 control_request 未存進 pendingControlLines，崩潰重載後權限卡消失

    @MainActor
    func testH09_controlRequestWhileWebOpenReplaysAfterWebContentCrashReload() throws {
        let dir = try makeTempDir(prefix: "health0918-h09")
        defer { try? FileManager.default.removeItem(at: dir) }

        let (pane, session, js) = makeIsolatedPane(directory: dir.path)
        pane.ensureWeb()
        pane.handleWebReady(docId: "doc-h09-1")
        XCTAssertTrue(pane.hasWeb)
        XCTAssertTrue(pane.webReadyForTest)
        js.scripts.removeAll()

        let reqID = "req-h09-perm-1"
        let reqObj: [String: Any] = [
            "type": "control_request",
            "request_id": reqID,
            "request": [
                "subtype": "can_use_tool",
                "tool_name": "Bash",
                "tool_use_id": "toolu_h09_1",
                "input": ["command": "echo ok"],
            ],
        ]
        let reqLine = try jsonLine(reqObj)
        session.processClaudeEvent(line: reqLine, event: reqObj)

        XCTAssertTrue(session.hasPendingPermission, "測試前提：session 應記住尚未回覆的權限請求")
        XCTAssertTrue(
            js.scripts.contains { $0.hasPrefix("wb.event(") && $0.contains(reqID) },
            "測試前提：崩潰前網頁應已收到即時 control_request 事件"
        )

        // 模擬 WebContent 程序崩潰並重載完成
        js.scripts.removeAll()
        let web = try XCTUnwrap(pane.webForTest)
        pane.webViewWebContentProcessDidTerminate(web)
        XCTAssertFalse(pane.webReadyForTest)

        pane.handleWebReady(docId: "doc-h09-2")
        XCTAssertTrue(pane.webReadyForTest)

        XCTAssertTrue(
            js.scripts.contains { $0.hasPrefix("wb.event(") && $0.contains(reqID) },
            "網頁開啟期間（web != nil）收到的未回覆 control_request，在 WebContent 崩潰重載完成後必須重播給網頁"
        )

        // 非回歸：Claude 收回該權限詢問後，再次重載不可重播已取消的權限卡
        let cancelObj: [String: Any] = ["type": "control_cancel_request", "request_id": reqID]
        let cancelLine = try jsonLine(cancelObj)
        session.processClaudeEvent(line: cancelLine, event: cancelObj)

        js.scripts.removeAll()
        pane.webViewWebContentProcessDidTerminate(web)
        pane.handleWebReady(docId: "doc-h09-3")
        XCTAssertFalse(
            js.scripts.contains { $0.hasPrefix("wb.event(") && $0.contains(reqID) },
            "已透過 control_cancel_request 收回的權限請求，重載後不可再次重播"
        )
    }

    // MARK: - 15. CodeLab 切到 .noAI 再切回後，派工中斷提示列永久隱藏

    @MainActor
    func testH15_dispatchBannerRestoresAfterLeavingCodeLabNoAIMode() throws {
        let dir = try makeTempDir(prefix: "health0918-h15")
        defer { try? FileManager.default.removeItem(at: dir) }

        let (pane, _, _) = makeIsolatedPane(directory: dir.path)
        pane.frame = NSRect(x: 0, y: 0, width: 1000, height: 600)
        pane.attachCodeLab(directory: dir.path, key: "h15-\(UUID().uuidString)")
        let lab = try XCTUnwrap(pane.codeLab)
        lab.setMode(.below)
        pane.ensureWeb()

        let dispatch = CommanderDispatch(
            messageID: "msg-h15-1",
            assignerID: UUID(),
            sequence: 1,
            started: false,
            state: .interruptedUnacked,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        pane.updateDispatchBanner(dispatches: [dispatch])
        pane.layoutSubtreeIfNeeded()

        XCTAssertNotNil(pane.currentDispatchBannerModel)
        XCTAssertFalse(pane.isDispatchBannerHiddenForTest, "初始在 .below 版面應顯示派工中斷提示列")
        XCTAssertGreaterThan(pane.dispatchBannerFrameForTest.height, 0, "初始顯示時提示列應分配非零高度")

        // 切到不用 AI（.noAI）：應隱藏提示列
        lab.setMode(.noAI)
        pane.layoutSubtreeIfNeeded()
        XCTAssertTrue(pane.isDispatchBannerHiddenForTest, "切到 .noAI 版面時派工中斷提示列應隱藏")

        // 切回顯示 AI 版面（.below）：既有派工中斷提示列必須重新顯示並分配版面
        lab.setMode(.below)
        pane.layoutSubtreeIfNeeded()
        XCTAssertFalse(
            pane.isDispatchBannerHiddenForTest,
            "CodeLab 從 .noAI 切回顯示 AI 版面後，既有派工中斷提示列不可永久隱藏"
        )
        XCTAssertGreaterThan(pane.dispatchBannerFrameForTest.height, 0, "切回顯示 AI 版面後提示列應重新分配高度")
        XCTAssertGreaterThan(pane.dispatchBannerFrameForTest.width, 0, "切回顯示 AI 版面後提示列應重新分配寬度")

        // 即使外部以同一筆派工重呼 updateDispatchBanner，也應維持可見
        pane.updateDispatchBanner(dispatches: [dispatch])
        pane.layoutSubtreeIfNeeded()
        XCTAssertFalse(pane.isDispatchBannerHiddenForTest)

        // 非回歸：清空派工後提示列應隱藏
        pane.updateDispatchBanner(dispatches: [])
        pane.layoutSubtreeIfNeeded()
        XCTAssertTrue(pane.isDispatchBannerHiddenForTest, "清空可處理派工後提示列應隱藏")
    }

    // MARK: - 16a. WebContent 崩潰自動重載後遺失主題、引擎名與桌寵留白

    @MainActor
    func testH16a_autoCrashReloadRestoresThemeAgentAndPetInset() throws {
        let dir = try makeTempDir(prefix: "health0918-h16a")
        defer { try? FileManager.default.removeItem(at: dir) }

        let (pane, _, js) = makeIsolatedPane(directory: dir.path) { session in
            session.agyModel = "gemini-4-hydrogen-high"
        }
        pane.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        pane.petReserve = NSSize(width: 180, height: 220)
        pane.ensureWeb()
        pane.layoutSubtreeIfNeeded()
        pane.handleWebReady(docId: "doc-h16a-1")
        pane.layoutSubtreeIfNeeded()

        // 測試前提：首次建立網頁會送出主題、程式碼配色、引擎名與桌寵留白
        XCTAssertTrue(js.scripts.contains { $0.hasPrefix("wb.setTheme(") })
        XCTAssertTrue(js.scripts.contains { $0.hasPrefix("wb.setCodeColors(") })
        XCTAssertTrue(js.scripts.contains("wb.setAgent(\"agy\")"))
        XCTAssertTrue(js.scripts.contains { $0.hasPrefix("wb.setPetInset(180, ") })

        // 模擬 WebContent 自動崩潰重載
        js.scripts.removeAll()
        let web = try XCTUnwrap(pane.webForTest)
        pane.webViewWebContentProcessDidTerminate(web)
        pane.layoutSubtreeIfNeeded()
        pane.handleWebReady(docId: "doc-h16a-2")
        pane.layoutSubtreeIfNeeded()

        XCTAssertTrue(
            js.scripts.contains { $0.hasPrefix("wb.setTheme(") },
            "WebContent 崩潰自動重載後必須重送主題（wb.setTheme）"
        )
        XCTAssertTrue(
            js.scripts.contains { $0.hasPrefix("wb.setCodeColors(") },
            "WebContent 崩潰自動重載後必須重送程式碼配色（wb.setCodeColors）"
        )
        XCTAssertTrue(
            js.scripts.contains("wb.setAgent(\"agy\")"),
            "WebContent 崩潰自動重載後必須重送實際引擎名稱（wb.setAgent）"
        )
        XCTAssertTrue(
            js.scripts.contains { $0.hasPrefix("wb.setPetInset(180, ") },
            "WebContent 崩潰自動重載後必須觸發 layout 並重送桌寵留白（wb.setPetInset）"
        )
    }

    // MARK: - 16b. 手動崩潰重載（reloadAfterCrash）遺失主題、引擎名、桌寵留白且漏清 older 游標

    @MainActor
    func testH16b_manualReloadAfterCrashRestoresThemeAgentPetInsetAndClearsOlder() throws {
        let dir = try makeTempDir(prefix: "health0918-h16b")
        defer { try? FileManager.default.removeItem(at: dir) }

        let transcriptURL = dir.appendingPathComponent("h16b.jsonl")
        let sampleLines = [
            try jsonLine([
                "type": "user",
                "uuid": "u-h16b-1",
                "timestamp": "2026-11-23T01:00:00.000Z",
                "message": ["role": "user", "content": "第一則"],
            ]),
            try jsonLine([
                "type": "assistant",
                "uuid": "a-h16b-1",
                "timestamp": "2026-11-23T01:00:05.000Z",
                "message": ["role": "assistant", "content": [["type": "text", "text": "回覆"]]],
            ]),
        ]
        try (sampleLines.joined(separator: "\n") + "\n").write(to: transcriptURL, atomically: true, encoding: .utf8)

        let (pane, _, js) = makeIsolatedPane(directory: dir.path) { session in
            session.codexModel = "gpt-5"
        }
        pane.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        pane.petReserve = NSSize(width: 180, height: 220)
        pane.ensureWeb()
        pane.layoutSubtreeIfNeeded()
        pane.handleWebReady(docId: "doc-h16b-1")

        let web = try XCTUnwrap(pane.webForTest)
        for n in 1...3 {
            pane.webViewWebContentProcessDidTerminate(web)
            pane.handleWebReady(docId: "doc-h16b-auto-\(n)")
        }

        // 第 3 次重載後已重新排版並持有 older ChainReader，接著 1 分鐘內第 4 次崩潰進入原生重載覆蓋層
        pane.needsLayout = true
        pane.layoutSubtreeIfNeeded()
        let staleReader = ChainReader([(transcriptURL, "Claude")])
        XCTAssertTrue(staleReader.hasMore)
        pane.setOlderStateForTest(reader: staleReader)
        XCTAssertTrue(pane.hasOlderReaderForTest)

        pane.webViewWebContentProcessDidTerminate(web)
        XCTAssertTrue(pane.crashOverlayShownForTest, "1 分鐘內第 4 次崩潰應顯示原生重載按鈕覆蓋層")
        XCTAssertTrue(pane.hasOlderReaderForTest)

        js.scripts.removeAll()
        pane.pressReloadAfterCrashForTest()
        XCTAssertFalse(pane.crashOverlayShownForTest)
        XCTAssertFalse(
            pane.hasOlderReaderForTest,
            "reloadAfterCrash() 手動重載必須清空舊 older 游標，避免殘留舊 ChainReader"
        )

        pane.layoutSubtreeIfNeeded()
        pane.handleWebReady(docId: "doc-h16b-manual")
        pane.layoutSubtreeIfNeeded()

        XCTAssertTrue(
            js.scripts.contains { $0.hasPrefix("wb.setTheme(") },
            "手動崩潰重載後必須重送主題（wb.setTheme）"
        )
        XCTAssertTrue(
            js.scripts.contains { $0.hasPrefix("wb.setCodeColors(") },
            "手動崩潰重載後必須重送程式碼配色（wb.setCodeColors）"
        )
        XCTAssertTrue(
            js.scripts.contains("wb.setAgent(\"Codex\")"),
            "手動崩潰重載後必須重送實際引擎名稱（wb.setAgent）"
        )
        XCTAssertTrue(
            js.scripts.contains { $0.hasPrefix("wb.setPetInset(180, ") },
            "手動崩潰重載後必須清空 lastPetInset 並重送桌寵留白（wb.setPetInset）"
        )
    }

    // MARK: - 17. loadOlder() 缺乏防重入保護，連續觸發重複插入 ! 指令卡片且漏跨頁去重

    @MainActor
    func testH17_reentrantLoadOlderDoesNotDuplicateBangCardsOrBreakQueuedDedup() throws {
        let dir = try makeTempDir(prefix: "health0918-h17")
        defer { try? FileManager.default.removeItem(at: dir) }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let base = try XCTUnwrap(iso.date(from: "2026-11-23T01:00:00.000Z"))

        var rawLines: [String] = []
        rawLines.reserveCapacity(302)

        // 較舊第 2 頁（2 筆）：包含跨頁重複的 type: "user" 回送紀錄
        rawLines.append(try jsonLine([
            "type": "assistant",
            "uuid": "a-h17-oldest",
            "timestamp": iso.string(from: base),
            "message": ["role": "assistant", "content": [["type": "text", "text": "最舊頁內容"]]],
        ]))
        rawLines.append(try jsonLine([
            "type": "user",
            "uuid": "u-h17-cross-page",
            "timestamp": iso.string(from: base.addingTimeInterval(60)),
            "message": ["role": "user", "content": "跨頁去重測試訊息"],
        ]))

        // 較新第 1 頁（300 筆）：299 筆填充訊息（02:00:00 起）＋ 1 筆對應同 source_uuid 的 queued_command
        for i in 0..<299 {
            rawLines.append(try jsonLine([
                "type": "assistant",
                "uuid": "a-h17-p1-\(i)",
                "timestamp": iso.string(from: base.addingTimeInterval(3600 + Double(i))),
                "message": ["role": "assistant", "content": [["type": "text", "text": "filler-\(i)"]]],
            ]))
        }
        rawLines.append(try jsonLine([
            "type": "attachment",
            "uuid": "att-h17-cross-page",
            "timestamp": iso.string(from: base.addingTimeInterval(3600 + 300)),
            "attachment": [
                "type": "queued_command",
                "commandMode": "prompt",
                "source_uuid": "u-h17-cross-page",
                "prompt": "跨頁去重測試訊息",
            ],
        ]))

        let transcriptURL = dir.appendingPathComponent("h17-older.jsonl")
        try (rawLines.joined(separator: "\n") + "\n").write(to: transcriptURL, atomically: true, encoding: .utf8)

        let bangTime = base.addingTimeInterval(3600 + 150)  // 02:02:30.000Z，僅屬於第 1 頁 [02:00:00, 03:00:00)
        let bangFloor = base.addingTimeInterval(7200)       // 03:00:00.000Z
        var bang = BangRecord(id: "bang-h17-1", cmd: "echo h17", cwd: dir.path, at: bangTime)
        bang.code = 0
        bang.secs = 0.1
        bang.status = "done"

        let (pane, _, js) = makeIsolatedPane(directory: dir.path)
        pane.ensureWeb()
        pane.handleWebReady(docId: "doc-h17-1")
        let reader = ChainReader([(transcriptURL, "Claude")])
        pane.setOlderStateForTest(reader: reader, bangRecords: [bang], bangFloor: bangFloor)
        js.scripts.removeAll()

        // 主執行緒同步連續觸發兩次 loadOlder()（模擬第 1 次尚未回主執行緒更新狀態前就重入）
        pane.loadOlder()
        pane.loadOlder()
        drainOlderLoads(pane)

        // 若修法採「載入中忽略重入」，此時只載完第 1 頁；補呼叫一次載入第 2 頁以驗證完整跨頁結果
        if pane.hasMoreOlderForTest {
            pane.loadOlder()
            drainOlderLoads(pane)
        }

        let allItems = try parsePrependedItems(from: js.scripts)
        let oldestCount = allItems.filter {
            ($0["type"] as? String) == "assistant" && ($0["uuid"] as? String) == "a-h17-oldest"
        }.count
        let bangCount = allItems.filter {
            ($0["type"] as? String) == "wbBang"
                && (($0["rec"] as? [String: Any])?["id"] as? String) == "bang-h17-1"
        }.count
        let dupUserCount = allItems.filter {
            ($0["type"] as? String) == "user"
                && (($0["uuid"] as? String)?.lowercased()) == "u-h17-cross-page"
        }.count

        XCTAssertEqual(oldestCount, 1, "測試前提：第 2 頁的最舊訊息應成功載入一次")
        XCTAssertEqual(
            bangCount,
            1,
            "連續觸發 loadOlder() 時，同一筆 ! 指令卡片只應插入一次，不可因共用過期 bangFloor 跨頁重複插入"
        )
        XCTAssertEqual(
            dupUserCount,
            1,
            "連續觸發 loadOlder() 時，較新頁 queued_command 與較舊頁 user 回送必須正確去重，只出現一次"
        )
    }

    // MARK: - 18a. 舊 BangRun 的 bangEnd 晚到時未檢查 bangRun?.id == id

    @MainActor
    func testH18a_staleBangEndDoesNotCorruptActiveBangRun() throws {
        let dir = try makeTempDir(prefix: "health0918-h18a")
        defer { try? FileManager.default.removeItem(at: dir) }

        let (pane, _, js) = makeIsolatedPane(directory: dir.path)
        pane.ensureWeb()
        pane.handleWebReady(docId: "doc-h18a-1")
        js.scripts.removeAll()

        var startedRuns: [BangRun] = []
        pane.bangStartHandler = { run in startedRuns.append(run) }
        pane.sendBangReplyHandler = { _ in true }

        // 第 1 個指令未啟動 proc（同 BangRun.start() 中 p.run() 失敗後 proc == nil、isRunning == false 但 onEnd 仍在排隊）
        XCTAssertTrue(pane.runBang("echo first"))
        XCTAssertEqual(startedRuns.count, 1)
        let run1 = startedRuns[0]

        // 新指令在舊指令 onEnd 抵達前啟動
        XCTAssertTrue(pane.runBang("echo second"))
        XCTAssertEqual(startedRuns.count, 2)
        let run2 = startedRuns[1]
        XCTAssertTrue(pane.bangRunForTest === run2)
        XCTAssertTrue(pane.inputBar.bangRunning)

        // 新指令先產出一段尚在 bangBuf 緩衝的輸出，接著舊指令的 onEnd 抵達
        run2.onChunk?("NEW_RUN_OUTPUT\n", false)
        run1.onEnd?(nil, "done", 0.05)

        XCTAssertTrue(
            pane.bangRunForTest === run2,
            "舊指令的 bangEnd 晚到時不可把正在執行的新 bangRun 清空為 nil"
        )
        XCTAssertTrue(
            pane.inputBar.bangRunning,
            "舊指令的 bangEnd 晚到時不可把新指令的 inputBar.bangRunning 改成 false"
        )
        let misroutedToOldCard = js.scripts.contains {
            $0.hasPrefix("wb.bangOut(\(ChatPane.jsString(run1.id)),") && $0.contains("NEW_RUN_OUTPUT")
        }
        XCTAssertFalse(
            misroutedToOldCard,
            "舊指令的 bangEnd 不可把新指令留在 bangBuf 的輸出錯貼到舊指令卡片"
        )

        // 清理收尾
        run2.onEnd?(0, "done", 0.1)
    }
}
