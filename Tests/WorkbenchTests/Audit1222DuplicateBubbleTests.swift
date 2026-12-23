import AppKit
import WebKit
import XCTest
@testable import Workbench

/// 12/22 審查第 1 條：網頁卸載的背景聊天室被程式代送一則，打開後同一則畫兩次。
/// 用真的 ChatPane＋真的聊天網頁（不掛視窗）＋真的 Bridge 寫紀錄；不開 CLI、不連網。
final class Audit1222DuplicateBubbleTests: XCTestCase {
    private var cleanup: [URL] = []

    override func setUp() {
        super.setUp()
        EventLog.testSink = { _, _ in }
    }

    override func tearDown() {
        EventLog.testSink = nil
        cleanup.forEach { try? FileManager.default.removeItem(at: $0) }
        super.tearDown()
    }

    @MainActor
    private func makePane(_ configure: (ChatSession) -> Void) throws -> (ChatPane, ChatSession) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("audit1222-dup-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        cleanup.append(dir)
        let session = ChatSession(claudeSession: UUID(), directory: dir.path)
        session.isRunningForTest = true
        configure(session)
        let theme = Theme(font: .monospacedSystemFont(ofSize: 14, weight: .regular), boldFont: .monospacedSystemFont(ofSize: 14, weight: .bold),
                          lineSpacing: 1, light: Theme.defaultLight, dark: Theme.defaultDark)
        let pane = ChatPane(session: session, theme: theme)
        pane.bangLoadHandler = { _ in [] }
        pane.bangSaveHandler = { _, _ in }
        pane.persistOwnActivityHandler = { _, _ in }
        return (pane, session)
    }

    /// 握手完成、可以馬上送的 Codex（送出時就把使用者訊息寫進紀錄）
    @MainActor
    private func codexPane() throws -> (pane: ChatPane, session: ChatSession, transcript: URL) {
        let (pane, session) = try makePane { $0.codexModel = "gpt-6.3-astra" }
        let url = try XCTUnwrap(session.transcriptURL)
        XCTAssertTrue(url.path.hasPrefix(NSTemporaryDirectory()) || url.path.contains("workbench-tests-"), "紀錄只能寫在暫存資料夾：\(url.path)")
        cleanup.append(url)
        let bridge = CodexBridge(session: session.claudeSession, directory: session.directory, model: "gpt-6.3-astra",
                                 transcriptURL: url, loadThread: { nil }, saveThread: { _ in })
        bridge.start()
        bridge.incoming(["id": 1, "result": [:]])
        bridge.incoming(["id": 2, "result": ["thread": ["id": "t-1"]]])
        session.outgoingWriteForTest = { bridge.outgoing($0); return true }
        return (pane, session, url)
    }

    @MainActor
    private func waitReady(_ pane: ChatPane) {
        let end = Date().addingTimeInterval(15)
        while !pane.webReadyForTest, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(pane.webReadyForTest, "聊天網頁沒有 ready")
    }

    /// 畫面上實際有幾份這段文字：使用者泡泡、提示列
    @MainActor
    private func count(_ text: String, _ pane: ChatPane) throws -> (bubbles: Int, notices: Int) {
        let web = try XCTUnwrap(pane.webForTest)
        let quoted = String(decoding: try JSONSerialization.data(withJSONObject: [text]), as: UTF8.self)
        let js = """
        (() => { const t = \(quoted)[0]; const n = (s) => [...document.querySelectorAll(s)].filter((e) => e.textContent.includes(t)).length;
          return [n('.turn.user .bubble-t'), n('.notice')]; })()
        """
        var out: [Int]?
        var done = false
        web.evaluateJavaScript(js) { r, e in out = r as? [Int]; if let e { XCTFail("\(e)") }; done = true }
        let end = Date().addingTimeInterval(5)
        while !done, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        let v = try XCTUnwrap(out)
        return (v[0], v[1])
    }

    private func recordedUsers(_ url: URL) -> [[String: Any]] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n")
            .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
            .filter { $0["type"] as? String == "user" }
    }

    @MainActor
    func testDispatchedMessageShowsOnceAfterWebRebuild() throws {
        let (pane, _, url) = try codexPane()
        XCTAssertFalse(pane.hasWeb)
        XCTAssertTrue(pane.sendText("請檢查 build 失敗原因"))
        XCTAssertEqual(recordedUsers(url).count, 1, "前提：Codex 送出當下就寫進紀錄，早於網頁讀歷史")
        waitReady(pane)
        XCTAssertEqual(try count("請檢查 build 失敗原因", pane).bubbles, 1, "同一則只能出現一次")
    }

    @MainActor
    func testAutomatedNoticeShowsOnceAfterWebRebuild() throws {
        let (pane, _, url) = try codexPane()
        XCTAssertTrue(pane.sendAutomatedText("額度續做：請接續", source: "額度續做"))
        XCTAssertEqual(recordedUsers(url).count, 1)
        waitReady(pane)
        let n = try count("額度續做：請接續", pane)
        XCTAssertEqual(n.notices, 1, "自動派工提示同一則只能出現一次")
        XCTAssertEqual(n.bubbles, 0)
    }

    /// 真的連送兩則一樣的話：兩則都要在（第一則已在紀錄、第二則還在排隊）
    @MainActor
    func testTwoIdenticalMessagesBothStay() throws {
        let (pane, _, url) = try codexPane()
        XCTAssertTrue(pane.sendText("繼續"))
        XCTAssertTrue(pane.sendText("繼續"))
        XCTAssertEqual(recordedUsers(url).count, 1, "前提：第二則在排隊，還沒寫進紀錄")
        waitReady(pane)
        XCTAssertEqual(try count("繼續", pane).bubbles, 2)
    }

    /// 以前講過一樣的話（舊紀錄沒有 uuid）：新的那則不能被當成重複
    @MainActor
    func testSameTextInOldHistoryDoesNotHideNewMessage() throws {
        let (pane, _, url) = try codexPane()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((#"{"type":"user","timestamp":"2026-12-20T01:00:00.000Z","message":{"role":"user","content":"繼續"}}"# + "\n"
                  + #"{"type":"assistant","timestamp":"2026-12-20T01:00:01.000Z","message":{"id":"m1","role":"assistant","content":[{"type":"text","text":"好"}]}}"# + "\n").utf8).write(to: url)
        XCTAssertTrue(pane.sendText("繼續"))
        waitReady(pane)
        XCTAssertEqual(try count("繼續", pane).bubbles, 2)
    }

    /// Claude CLI 自己寫紀錄、沿用送進去的 uuid（12/22 用 2.1.354 實測：讀到後約 0.1 秒寫入，回送要等第一個回應）
    @MainActor
    func testClaudeWrittenTranscriptShowsOnce() throws {
        let (pane, session) = try makePane { _ in }
        let url = try XCTUnwrap(session.transcriptURL)
        XCTAssertTrue(url.path.hasPrefix(try XCTUnwrap(ClaudeTestRoots.unitRoot).path), "紀錄只能寫在暫存資料夾：\(url.path)")
        cleanup.append(url)
        session.outgoingWriteForTest = { obj in
            guard obj["type"] as? String == "user", let u = obj["uuid"] else { return true }
            let line = try! JSONSerialization.data(withJSONObject: ["type": "user", "uuid": u, "timestamp": "2026-12-22T03:00:00.000Z", "message": obj["message"]!])
            try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let old = (try? Data(contentsOf: url)) ?? Data()
            try! (old + line + Data([0x0a])).write(to: url)
            return true
        }
        XCTAssertTrue(pane.sendText("看一下這個"))
        XCTAssertEqual(recordedUsers(url).count, 1)
        waitReady(pane)
        XCTAssertEqual(try count("看一下這個", pane).bubbles, 1)
    }

    // MARK: 各引擎寫的使用者訊息都帶 uuid（去重靠它）

    private func tempFile() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("audit1222-\(UUID().uuidString).jsonl")
        cleanup.append(u)
        return u
    }

    private func message(_ uuid: String) -> [String: Any] {
        ["type": "user", "uuid": uuid, "message": ["role": "user", "content": "內容 \(uuid)"]]
    }

    func testBridgesRecordMessageUUID() throws {
        let dir = FileManager.default.temporaryDirectory.path

        let codexFile = tempFile()
        let codex = CodexBridge(session: UUID(), directory: dir, model: "m", transcriptURL: codexFile, loadThread: { nil }, saveThread: { _ in })
        codex.start()
        codex.incoming(["id": 1, "result": [:]])
        codex.incoming(["id": 2, "result": ["thread": ["id": "t"]]])
        codex.outgoing(message("u-codex"))
        XCTAssertEqual(recordedUsers(codexFile).map { $0["uuid"] as? String }, ["u-codex"])

        let copilotFile = tempFile()
        let copilot = CopilotBridge(session: UUID(), directory: dir, model: "auto", transcriptURL: copilotFile,
                                    loadSessionID: { nil }, saveSessionID: { _ in })
        copilot.start()
        copilot.incoming(["id": 1, "result": [:]])
        copilot.incoming(["id": 2, "result": ["sessionId": "s"]])
        copilot.outgoing(message("u-copilot"))
        XCTAssertEqual(recordedUsers(copilotFile).map { $0["uuid"] as? String }, ["u-copilot"])

        let agyFile = tempFile()
        let agy = AgyBridge(session: UUID(), model: "fake", transcriptURL: agyFile)
        XCTAssertNotNil(agy.outgoing(message("u-agy")))
        _ = agy.incoming(["event": "step_update", "step_update": ["step_type": "user_input", "step_index": 0, "state": "DONE"]])
        XCTAssertEqual(recordedUsers(agyFile).map { $0["uuid"] as? String }, ["u-agy"])

        let localFile = tempFile()
        let local = LocalBridge(session: UUID(), directory: dir, model: "ext:audit1222", transcriptURL: localFile)
        local.ensureLocalServer = { _, _ in }
        local.ensureExternalServer = { _, _ in UUID() }
        local.outgoing(message("u-local"))
        XCTAssertEqual(recordedUsers(localFile).map { $0["uuid"] as? String }, ["u-local"])
    }
}
