import AppKit
import Foundation
import WebKit
import XCTest
@testable import Workbench

final class HeldPeerMessageAndDefaultPermTests: XCTestCase {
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
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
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

    private func jsonLine(_ obj: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func heldEvent(
        holdID: String = "hold-1",
        state: String = "held",
        from: String = "chief-id",
        fromName: String = "codenv總指揮",
        cause: String? = "mode-mismatch",
        canDeliver: Bool? = true,
        sessionClass: String? = "prompting",
        alwaysScope: String? = "mine",
        previewText: String? = "請幫忙檢查這個問題",
        outcome: String? = nil
    ) -> [String: Any] {
        var obj: [String: Any] = [
            "type": "system",
            "subtype": "peer_message_hold",
            "state": state,
            "hold_id": holdID,
            "lane": "socket",
            "from": from,
            "from_name": fromName,
        ]
        if let cause { obj["cause"] = cause }
        if let canDeliver { obj["can_deliver"] = canDeliver }
        if let sessionClass { obj["session_class"] = sessionClass }
        if let alwaysScope { obj["always_scope"] = alwaysScope }
        if let previewText {
            obj["preview"] = [
                "text": previewText,
                "total_chars": previewText.utf16.count,
                "other_blocks": 0,
                "is_whole": true,
            ] as [String: Any]
        }
        if let outcome { obj["outcome"] = outcome }
        return obj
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

    private func makeStoreFixture() throws -> (
        store: Store,
        dir: URL,
        session: SessionLayout,
        chief: Conversation,
        area: ConvGroup,
        lead: Conversation,
        project: Project
    ) {
        let dir = try makeTempDir(prefix: "held-perm-store")
        let projDir = dir.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)

        let store = Store(directory: dir)
        store.projects = []
        store.conversations = []
        store.sessions = []
        store.groups = []
        store.status = [:]

        let root = ConvGroup(name: "總指揮組")
        let area = ConvGroup(name: "子區", parentID: root.id)
        store.groups = [root, area]

        let project = Project(name: "proj", path: projDir.path, groupID: root.id)
        store.projects = [project]

        var chief = Conversation(projectID: project.id, title: "測試總指揮")
        chief.groupID = root.id
        chief.model = "opus"

        var lead = Conversation(projectID: project.id, title: "測試區長")
        lead.groupID = area.id
        lead.model = "sonnet"
        if let idx = store.groups.firstIndex(where: { $0.id == area.id }) {
            store.groups[idx].areaLeadID = lead.id
        }

        store.conversations = [chief, lead]
        var session = SessionLayout(name: "測試指揮", windows: [], groups: [root.id], chief: chief.id)
        session.commanderKind = "single"
        store.sessions = [session]

        return (store, dir, session, chief, area, lead, project)
    }

    // MARK: - Part A & B: Protocol Builders & State Machine

    func testSetPeerDeliveryControlRequestOnlyDeclaresShowsHeldMessages() {
        let payload = ChatSession.setPeerDeliveryControlRequest(requestID: "req-peer-1")
        XCTAssertEqual(payload["type"] as? String, "control_request")
        XCTAssertEqual(payload["request_id"] as? String, "req-peer-1")
        let req = payload["request"] as? [String: Any]
        XCTAssertEqual(req?["subtype"] as? String, "set_peer_delivery")
        XCTAssertEqual(req?["shows_held_messages"] as? Bool, true)
        XCTAssertNil(req?["account"], "啟動握手不可自動開啟帳號層級永遠放行")
        XCTAssertNil(req?["session"], "啟動握手不可自動開啟對話層級永遠放行")
    }

    func testDecideHeldPeerMessageControlRequestValidation() {
        let deliverOnce = ChatSession.decideHeldPeerMessageControlRequest(
            requestID: "r1", holdID: "h1", decision: "deliver", always: nil
        )
        XCTAssertEqual(deliverOnce?["type"] as? String, "control_request")
        XCTAssertEqual(deliverOnce?["request_id"] as? String, "r1")
        let dReq = deliverOnce?["request"] as? [String: Any]
        XCTAssertEqual(dReq?["subtype"] as? String, "decide_held_peer_message")
        XCTAssertEqual(dReq?["hold_id"] as? String, "h1")
        XCTAssertEqual(dReq?["decision"] as? String, "deliver")
        XCTAssertNil(dReq?["always"])

        let deliverAlways = ChatSession.decideHeldPeerMessageControlRequest(
            requestID: "r2",
            holdID: "h2",
            decision: "deliver",
            always: .init(scope: "mine", madeIn: "bypass")
        )
        let aReq = deliverAlways?["request"] as? [String: Any]
        let always = aReq?["always"] as? [String: Any]
        XCTAssertEqual(always?["scope"] as? String, "mine")
        XCTAssertEqual(always?["made_in"] as? String, "bypass")

        let dropReq = ChatSession.decideHeldPeerMessageControlRequest(
            requestID: "r3", holdID: "h3", decision: "drop", always: nil
        )
        XCTAssertEqual((dropReq?["request"] as? [String: Any])?["decision"] as? String, "drop")

        // 非法組合一律拒絕
        XCTAssertNil(ChatSession.decideHeldPeerMessageControlRequest(holdID: "", decision: "deliver"))
        XCTAssertNil(ChatSession.decideHeldPeerMessageControlRequest(holdID: "h1", decision: "deny"))
        XCTAssertNil(ChatSession.decideHeldPeerMessageControlRequest(
            holdID: "h1", decision: "drop", always: .init(scope: "mine", madeIn: "prompting")
        ))
        XCTAssertNil(ChatSession.decideHeldPeerMessageControlRequest(
            holdID: "h1", decision: "deliver", always: .init(scope: "all", madeIn: "prompting")
        ))
        XCTAssertNil(ChatSession.decideHeldPeerMessageControlRequest(
            holdID: "h1", decision: "deliver", always: .init(scope: "mine", madeIn: "auto")
        ))
    }

    func testHeldPeerMessageStateMachineIdleHeldDroppedAndReleased() throws {
        let dir = try makeTempDir(prefix: "held-sm-idle")
        let session = ChatSession(claudeSession: UUID(), directory: dir.path)
        var statuses: [ChatStatus] = []
        session.onStatus = { statuses.append($0) }

        XCTAssertEqual(session.status, .idle)
        XCTAssertFalse(session.hasPendingHeldPeerMessage)
        XCTAssertNil(session.lastCrossSessionAt)

        // 1. 閒置時收到 held → 進入 .waiting 並更新 lastCrossSessionAt
        let h1 = heldEvent(holdID: "hold-idle-1", state: "held")
        session.processClaudeEvent(line: try jsonLine(h1), event: h1)
        XCTAssertEqual(session.status, .waiting)
        XCTAssertTrue(session.hasPendingHeldPeerMessage)
        XCTAssertEqual(session.pendingHeldPeerMessageIDs, ["hold-idle-1"])
        XCTAssertNotNil(session.lastCrossSessionAt)

        // 2. 收到 dropped → 回到 .idle（不可誤切成 .working）
        let d1 = heldEvent(holdID: "hold-idle-1", state: "dropped", cause: nil, canDeliver: nil, sessionClass: nil, alwaysScope: nil, previewText: nil, outcome: "denied")
        session.processClaudeEvent(line: try jsonLine(d1), event: d1)
        XCTAssertEqual(session.status, .idle)
        XCTAssertFalse(session.hasPendingHeldPeerMessage)
        XCTAssertEqual(statuses, [.waiting, .idle])

        // 3. 再度收到兩筆 held，釋放第一筆仍保持 .waiting，兩筆都釋放才回 .idle
        let h2 = heldEvent(holdID: "hold-2", state: "held")
        let h3 = heldEvent(holdID: "hold-3", state: "held")
        session.processClaudeEvent(line: try jsonLine(h2), event: h2)
        session.processClaudeEvent(line: try jsonLine(h3), event: h3)
        XCTAssertEqual(session.status, .waiting)
        XCTAssertEqual(session.pendingHeldPeerMessageIDs, ["hold-2", "hold-3"])

        let r2 = heldEvent(holdID: "hold-2", state: "released", cause: nil, canDeliver: nil, sessionClass: nil, alwaysScope: nil, previewText: nil)
        session.processClaudeEvent(line: try jsonLine(r2), event: r2)
        XCTAssertEqual(session.status, .waiting)
        XCTAssertEqual(session.pendingHeldPeerMessageIDs, ["hold-3"])

        let r3 = heldEvent(holdID: "hold-3", state: "released", cause: nil, canDeliver: nil, sessionClass: nil, alwaysScope: nil, previewText: nil)
        session.processClaudeEvent(line: try jsonLine(r3), event: r3)
        XCTAssertEqual(session.status, .idle)
        XCTAssertFalse(session.hasPendingHeldPeerMessage)
    }

    func testHeldPeerMessageSurvivesTurnResultAndRestoresWorkingWhenTurnStillActive() throws {
        let dir = try makeTempDir(prefix: "held-sm-turn")
        let session = ChatSession(claudeSession: UUID(), directory: dir.path)

        // 主回合進行中
        let assistantObj: [String: Any] = ["type": "assistant", "message": ["content": [["type": "text", "text": "處理中"]]]]
        session.processClaudeEvent(line: try jsonLine(assistantObj), event: assistantObj)
        XCTAssertEqual(session.status, .working)

        // 回合進行中收到跨聊天室 held → 切 .waiting
        let h1 = heldEvent(holdID: "hold-during-turn", state: "held")
        session.processClaudeEvent(line: try jsonLine(h1), event: h1)
        XCTAssertEqual(session.status, .waiting)

        // 後續串流片段不得把 .waiting 蓋回 .working
        let streamObj: [String: Any] = ["type": "stream_event", "event": ["type": "content_block_delta"]]
        session.processClaudeEvent(line: try jsonLine(streamObj), event: streamObj)
        XCTAssertEqual(session.status, .waiting)

        // 主回合先結束（result）：不得誤清空 heldPeerMessages，status 須維持 .waiting
        let resultObj: [String: Any] = ["type": "result", "subtype": "success", "is_error": false]
        session.processClaudeEvent(line: try jsonLine(resultObj), event: resultObj)
        XCTAssertTrue(session.hasPendingHeldPeerMessage, "一般 result 不得清掉仍處於 held 的跨聊天室訊息")
        XCTAssertEqual(session.status, .waiting)

        // 此時該 held 訊息被釋放，因主回合已結束，回到 .idle
        let r1 = heldEvent(holdID: "hold-during-turn", state: "released", cause: nil, canDeliver: nil, sessionClass: nil, alwaysScope: nil, previewText: nil)
        session.processClaudeEvent(line: try jsonLine(r1), event: r1)
        XCTAssertEqual(session.status, .idle)

        // 另一情境：主回合仍在進行中，held 訊息先被拒絕 → 應恢復為 .working
        session.processClaudeEvent(line: try jsonLine(assistantObj), event: assistantObj)
        XCTAssertEqual(session.status, .working)
        let h2 = heldEvent(holdID: "hold-drop-mid-turn", state: "held")
        session.processClaudeEvent(line: try jsonLine(h2), event: h2)
        XCTAssertEqual(session.status, .waiting)
        let d2 = heldEvent(holdID: "hold-drop-mid-turn", state: "dropped", cause: nil, canDeliver: nil, sessionClass: nil, alwaysScope: nil, previewText: nil, outcome: "denied")
        session.processClaudeEvent(line: try jsonLine(d2), event: d2)
        XCTAssertEqual(session.status, .working, "主回合尚未結束時解除 held 應回到 .working")
    }

    func testHeldPeerMessageCoexistsWithToolPermission() throws {
        let dir = try makeTempDir(prefix: "held-sm-coexist")
        let session = ChatSession(claudeSession: UUID(), directory: dir.path)
        session.outgoingWriteForTest = { _ in true }

        let toolPerm: [String: Any] = [
            "type": "control_request",
            "request_id": "perm-1",
            "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "ls"]],
        ]
        session.processClaudeEvent(line: try jsonLine(toolPerm), event: toolPerm)
        let held = heldEvent(holdID: "hold-coexist", state: "held")
        session.processClaudeEvent(line: try jsonLine(held), event: held)
        XCTAssertEqual(session.status, .waiting)

        // 回答完工具權限後，held 還在 → 必須維持 .waiting
        session.answerPermission(requestID: "perm-1", behavior: "allow", updatedInput: [:], updatedPermissions: nil, message: nil)
        XCTAssertFalse(session.hasPendingPermission)
        XCTAssertTrue(session.hasPendingHeldPeerMessage)
        XCTAssertEqual(session.status, .waiting)

        // held 解除後回到 .working（因剛才 can_use_tool 在回合內）
        let rel = heldEvent(holdID: "hold-coexist", state: "released", cause: nil, canDeliver: nil, sessionClass: nil, alwaysScope: nil, previewText: nil)
        session.processClaudeEvent(line: try jsonLine(rel), event: rel)
        XCTAssertEqual(session.status, .working)
    }

    func testDecideHeldPeerMessageControlResponseOutcomes() throws {
        let dir = try makeTempDir(prefix: "held-sm-resp")
        let session = ChatSession(claudeSession: UUID(), directory: dir.path)
        var sentPayloads: [[String: Any]] = []
        session.outgoingWriteForTest = { obj in
            sentPayloads.append(obj)
            return true
        }
        var feedbacks: [ChatSession.HeldPeerMessageFeedback] = []
        session.onHeldPeerMessageFeedback = { feedbacks.append($0) }

        let held = heldEvent(holdID: "hold-resp-1", state: "held")
        session.processClaudeEvent(line: try jsonLine(held), event: held)

        // 1. 送出 deliver → 收到 outcome: "waiting" → 保留 pending、通知 waiting
        XCTAssertTrue(session.decideHeldPeerMessage(holdID: "hold-resp-1", decision: "deliver"))
        let reqID1 = try XCTUnwrap(sentPayloads.last?["request_id"] as? String)
        let waitResp: [String: Any] = [
            "type": "control_response",
            "response": [
                "subtype": "success",
                "request_id": reqID1,
                "response": ["outcome": "waiting"],
            ],
        ]
        session.processClaudeEvent(line: try jsonLine(waitResp), event: waitResp)
        XCTAssertTrue(session.hasPendingHeldPeerMessage)
        XCTAssertEqual(session.status, .waiting)
        XCTAssertEqual(feedbacks.last, .waiting(holdID: "hold-resp-1"))

        // 2. 再試送出 → 收到 outcome: "not-decidable" → 保留 pending、通知 failed
        XCTAssertTrue(session.decideHeldPeerMessage(holdID: "hold-resp-1", decision: "deliver"))
        let reqID2 = try XCTUnwrap(sentPayloads.last?["request_id"] as? String)
        let notDecidableResp: [String: Any] = [
            "type": "control_response",
            "response": [
                "subtype": "success",
                "request_id": reqID2,
                "response": ["outcome": "not-decidable"],
            ],
        ]
        session.processClaudeEvent(line: try jsonLine(notDecidableResp), event: notDecidableResp)
        XCTAssertTrue(session.hasPendingHeldPeerMessage)
        if case .failed(let hid, _) = feedbacks.last {
            XCTAssertEqual(hid, "hold-resp-1")
        } else {
            XCTFail("not-decidable 應回報 failed")
        }

        // 3. 收到 error → 保留 pending、通知 failed
        XCTAssertTrue(session.decideHeldPeerMessage(holdID: "hold-resp-1", decision: "drop"))
        let reqID3 = try XCTUnwrap(sentPayloads.last?["request_id"] as? String)
        let errResp: [String: Any] = [
            "type": "control_response",
            "response": [
                "subtype": "error",
                "request_id": reqID3,
                "error": "transient failure",
            ],
        ]
        session.processClaudeEvent(line: try jsonLine(errResp), event: errResp)
        XCTAssertTrue(session.hasPendingHeldPeerMessage)
        XCTAssertEqual(feedbacks.last, .failed(holdID: "hold-resp-1", message: "transient failure"))

        // 4. 收到 outcome: "gone" → 移除 pending、還原 .idle、通知 resolved
        XCTAssertTrue(session.decideHeldPeerMessage(holdID: "hold-resp-1", decision: "drop"))
        let reqID4 = try XCTUnwrap(sentPayloads.last?["request_id"] as? String)
        let goneResp: [String: Any] = [
            "type": "control_response",
            "response": [
                "subtype": "success",
                "request_id": reqID4,
                "response": ["outcome": "gone"],
            ],
        ]
        session.processClaudeEvent(line: try jsonLine(goneResp), event: goneResp)
        XCTAssertFalse(session.hasPendingHeldPeerMessage)
        XCTAssertEqual(session.status, .idle)
        if case .resolved(let hid, let outcome, let note) = feedbacks.last {
            XCTAssertEqual(hid, "hold-resp-1")
            XCTAssertEqual(outcome, "gone")
            XCTAssertFalse(note.isEmpty)
        } else {
            XCTFail("gone 應回報 resolved")
        }

        // 不存在的 hold_id 不可送出
        XCTAssertFalse(session.decideHeldPeerMessage(holdID: "hold-resp-1", decision: "deliver"))
    }

    func testIsCrossSessionTrafficIncludesPeerMessageHold() throws {
        let held = heldEvent(holdID: "hold-traffic-1", state: "held")
        XCTAssertTrue(ChatSession.isCrossSessionTraffic(line: try jsonLine(held), event: held))

        let initEv: [String: Any] = ["type": "system", "subtype": "init", "model": "claude-sonnet"]
        XCTAssertFalse(ChatSession.isCrossSessionTraffic(line: try jsonLine(initEv), event: initEv))
    }

    @MainActor
    func testChatPaneHeldPeerCacheReplayPreventUnloadAndMetaEnforcement() throws {
        let dir = try makeTempDir(prefix: "held-pane-replay")
        var sentPayloads: [[String: Any]] = []
        let (pane, session, js) = makeIsolatedPane(directory: dir.path) { s in
            s.outgoingWriteForTest = { obj in
                sentPayloads.append(obj)
                return true
            }
        }

        // 情境 1：網頁尚未建立（web == nil）時收到 peer_message_hold → 建立原生卡片，網頁不得收到核准資料
        XCTAssertFalse(pane.hasWeb)
        let h1 = heldEvent(
            holdID: "hold-pane-1",
            state: "held",
            canDeliver: true,
            sessionClass: "prompting",
            alwaysScope: "mine",
            previewText: "<script>alert(1)</script>"
        )
        session.processClaudeEvent(line: try jsonLine(h1), event: h1)
        XCTAssertTrue(pane.hasWeb, "收到 peer_message_hold 進入 waiting 時必須自動建立 WebView")
        XCTAssertEqual(pane.pendingHeldPeerIDsForTest, ["hold-pane-1"])
        XCTAssertFalse(pane.canUnloadWeb)

        pane.handleWebReady(docId: "doc-held-1")
        let replayHits = js.scripts.filter { $0.hasPrefix("wb.event(") && $0.contains("hold-pane-1") }
        XCTAssertTrue(replayHits.isEmpty)
        XCTAssertEqual(pane.pendingHeldPeerItemsForTest.first?.previewText, "<script>alert(1)</script>")
        XCTAssertFalse(pane.isHeldPeerPanelHiddenForTest)
        XCTAssertFalse(pane.canUnloadWeb, "有待核准保留訊息時不可卸載網頁")

        // 一般回合 result 不得清掉 held 快取，崩潰重載後仍保留原生面板
        let resObj: [String: Any] = ["type": "result", "subtype": "success", "is_error": false]
        session.processClaudeEvent(line: try jsonLine(resObj), event: resObj)
        XCTAssertEqual(pane.pendingHeldPeerIDsForTest, ["hold-pane-1"])
        XCTAssertFalse(pane.canUnloadWeb)

        js.scripts.removeAll()
        let web = try XCTUnwrap(pane.webForTest)
        pane.webViewWebContentProcessDidTerminate(web)
        pane.handleWebReady(docId: "doc-held-2")
        XCTAssertFalse(js.scripts.contains { $0.contains("hold-pane-1") })
        XCTAssertEqual(pane.pendingHeldPeerIDsForTest, ["hold-pane-1"])
        XCTAssertFalse(pane.isHeldPeerPanelHiddenForTest)

        // 直接呼叫原生決定函式，scope/made_in 取自事件中繼資料
        XCTAssertTrue(pane.decideHeldPeerMessageFromNativeUI(holdID: "hold-pane-1", action: "deliver_always"))
        let lastReq = try XCTUnwrap(sentPayloads.last?["request"] as? [String: Any])
        XCTAssertEqual(lastReq["subtype"] as? String, "decide_held_peer_message")
        XCTAssertEqual(lastReq["hold_id"] as? String, "hold-pane-1")
        XCTAssertEqual(lastReq["decision"] as? String, "deliver")
        let always = try XCTUnwrap(lastReq["always"] as? [String: Any])
        XCTAssertEqual(always["scope"] as? String, "mine")
        XCTAssertEqual(always["made_in"] as? String, "prompting")

        // 收到 released → 從快取移除、重載後不再重播、canUnloadWeb 恢復為 true
        let rel = heldEvent(holdID: "hold-pane-1", state: "released", cause: nil, canDeliver: nil, sessionClass: nil, alwaysScope: nil, previewText: nil)
        session.processClaudeEvent(line: try jsonLine(rel), event: rel)
        XCTAssertTrue(pane.pendingHeldPeerIDsForTest.isEmpty)
        XCTAssertTrue(pane.canUnloadWeb)

        js.scripts.removeAll()
        pane.webViewWebContentProcessDidTerminate(web)
        pane.handleWebReady(docId: "doc-held-3")
        XCTAssertFalse(js.scripts.contains { $0.hasPrefix("wb.event(") && $0.contains("hold-pane-1") })

        // 情境 2：can_deliver == false → deliver / deliver_always 必拒，只允許 drop
        sentPayloads.removeAll()
        let hNoDeliver = heldEvent(
            holdID: "hold-no-deliver",
            state: "held",
            cause: "explicit-setting",
            canDeliver: false,
            sessionClass: "bypass",
            alwaysScope: nil
        )
        session.processClaudeEvent(line: try jsonLine(hNoDeliver), event: hNoDeliver)
        XCTAssertFalse(pane.decideHeldPeerMessageFromNativeUI(holdID: "hold-no-deliver", action: "deliver"))
        XCTAssertFalse(pane.decideHeldPeerMessageFromNativeUI(holdID: "hold-no-deliver", action: "deliver_always"))
        XCTAssertTrue(sentPayloads.isEmpty, "can_deliver=false 時不可送出放行請求")
        XCTAssertTrue(pane.decideHeldPeerMessageFromNativeUI(holdID: "hold-no-deliver", action: "drop"))
        XCTAssertEqual((sentPayloads.last?["request"] as? [String: Any])?["decision"] as? String, "drop")

        // 程序主動結束 → 清空快取並收起原生面板
        js.scripts.removeAll()
        session.terminate(reason: .userStop)
        XCTAssertTrue(pane.pendingHeldPeerIDsForTest.isEmpty)
        XCTAssertFalse(session.hasPendingHeldPeerMessage)
        XCTAssertTrue(pane.isHeldPeerPanelHiddenForTest)
        XCTAssertTrue(pane.heldPeerDecisionButtonsForTest.isEmpty)
    }

    @MainActor
    func testWorkspaceIdleReleaseDoesNotReapPaneWithHeldPeerMessage() throws {
        _ = NSApplication.shared
        let fx = try makeStoreFixture()
        let bgConv = Conversation(projectID: fx.project.id, title: "背景接收格")
        fx.store.conversations.append(bgConv)

        let workspace = Workspace(store: fx.store, theme: makeTestTheme())
        guard let pane = workspace.pane(for: bgConv) as? ChatPane else {
            return XCTFail("預期取得 ChatPane")
        }
        pane.loadWebPageForTest = { _, _, _ in }
        pane.jsEvaluatorForTest = { _ in }
        workspace.woken.insert(bgConv.id)
        workspace.idleReleaseSeconds = 60
        workspace.crossSessionKeepSeconds = 120

        let held = heldEvent(holdID: "hold-idle-protect", state: "held")
        pane.session.processClaudeEvent(line: try jsonLine(held), event: held)
        XCTAssertTrue(pane.session.hasPendingHeldPeerMessage)

        let t0 = Date()
        workspace.releaseBackgroundIdle(now: t0)
        // 即使遠超過 15 分鐘閒置與 2 小時跨聊天室保活，只要仍有未核准 held 訊息絕不可回收
        workspace.releaseBackgroundIdle(now: t0.addingTimeInterval(10 * 3600))
        XCTAssertNotNil(workspace.panes[bgConv.id], "仍有未處理保留訊息的聊天室不可被閒置回收清掉")

        // 釋放後、再過超過門檻時間，才可正常回收
        let rel = heldEvent(holdID: "hold-idle-protect", state: "dropped", cause: nil, canDeliver: nil, sessionClass: nil, alwaysScope: nil, previewText: nil, outcome: "denied")
        pane.session.processClaudeEvent(line: try jsonLine(rel), event: rel)
        XCTAssertFalse(pane.session.hasPendingHeldPeerMessage)

        let afterDone = t0.addingTimeInterval(10 * 3600 + 300)
        workspace.releaseBackgroundIdle(now: afterDone)
        workspace.releaseBackgroundIdle(now: afterDone.addingTimeInterval(300))
        XCTAssertNil(workspace.panes[bgConv.id], "保留訊息處理完並超過閒置門檻後應正常回收")
    }

    func testSecurityBrowserServerExposesNoHeldMessageApprovalCommand() {
        let server = BrowserServer()
        for cmd in ["decide_held_peer_message", "approve_held", "approve_peer_message", "peer_message_hold", "set_peer_delivery"] {
            var reply: [String: Any]?
            server.handleRequestForTest(["cmd": cmd, "conv": UUID().uuidString, "hold_id": "h1", "decision": "deliver"]) {
                reply = $0
            }
            XCTAssertEqual(reply?["ok"] as? Bool, false, "BrowserServer 不得提供 \(cmd) 外部核准入口")
        }
    }

    // MARK: - Part C: codenv-todo new Claude Default Permission Follows Creator With Guard

    func testResolveNewChatPermissionClaudeFollowsCreatorWithinGeneralLimit() {
        // 1. engineDefault == nil，generalDefault == "auto"（rank 3）：建立者 ≤ auto 時跟建立者相同
        for mode in ["plan", "default", "acceptEdits", "auto"] {
            let r = resolveNewChatPermission(
                engine: .claude,
                predecessor: nil,
                engineDefault: nil,
                generalDefault: "auto",
                creatorMode: mode
            )
            XCTAssertEqual(r.mode, mode, "未明確指定且建立者模式 \(mode) 不超過 auto 時應跟建立者相同")
            XCTAssertEqual(r.source, "預設（跟建立者）")
        }

        // 2. 建立者比允許值寬（bypassPermissions > auto）→ 照原有權限把關，不得放寬
        let cappedAuto = resolveNewChatPermission(
            engine: .claude,
            predecessor: nil,
            engineDefault: nil,
            generalDefault: "auto",
            creatorMode: "bypassPermissions"
        )
        XCTAssertEqual(cappedAuto.mode, "auto")
        XCTAssertEqual(cappedAuto.source, "預設（跟一般新聊天室）")

        // 3. generalDefault == "default"（rank 1）：plan/default 跟建立者，acceptEdits/auto/bypassPermissions 皆收緊回 default
        XCTAssertEqual(
            resolveNewChatPermission(engine: .claude, predecessor: nil, engineDefault: nil, generalDefault: "default", creatorMode: "plan").mode,
            "plan"
        )
        XCTAssertEqual(
            resolveNewChatPermission(engine: .claude, predecessor: nil, engineDefault: nil, generalDefault: "default", creatorMode: "default").mode,
            "default"
        )
        for wider in ["acceptEdits", "auto", "bypassPermissions"] {
            let r = resolveNewChatPermission(
                engine: .claude,
                predecessor: nil,
                engineDefault: nil,
                generalDefault: "default",
                creatorMode: wider
            )
            XCTAssertEqual(r.mode, "default", "允許值為 default 時建立者 \(wider) 不得放寬")
            XCTAssertEqual(r.source, "每次都問")
        }

        // 4. generalDefault == nil（視為 default）：不可放寬
        XCTAssertEqual(
            resolveNewChatPermission(engine: .claude, predecessor: nil, engineDefault: nil, generalDefault: nil, creatorMode: "auto").mode,
            "default"
        )

        // 5. 明確指定仍受建立者限制
        for explicit in ["default", "auto", "bypassPermissions"] {
            for creator in ["plan", "default", "acceptEdits", "auto", "bypassPermissions"] {
                let r = resolveNewChatPermission(
                    engine: .claude,
                    predecessor: nil,
                    engineDefault: explicit,
                    generalDefault: "auto",
                    creatorMode: creator
                )
                let order = ["plan", "default", "acceptEdits", "auto", "bypassPermissions"]
                XCTAssertEqual(r.mode, order.first { $0 == explicit || $0 == creator })
            }
        }

        // 6. 非 Claude 引擎也受建立者限制
        for nonClaude: PermissionMode.Engine in [.codex, .copilot, .agy] {
            let r = resolveNewChatPermission(
                engine: nonClaude,
                predecessor: nil,
                engineDefault: nil,
                generalDefault: "auto",
                creatorMode: "plan"
            )
            XCTAssertEqual(r.mode, "plan")
            XCTAssertEqual(r.source, (nonClaude == .copilot ? "預設（跟「Claude 動檔案、跑指令前」）" : "預設（跟一般新聊天室）") + "（不超過建立者上限）")
        }
    }

    func testCommanderCreateAndEngineClaudeDefaultPermissionFollowsCreatorWithGuard() throws {
        // (1) 總指揮模式為 plan / default / acceptEdits / auto，未明確指定 Claude 預設 → 兩條路徑皆跟建立者相同
        for mode in ["plan", "default", "acceptEdits", "auto"] {
            let fx = try makeStoreFixture()
            fx.store.conversations[0].permissionMode = mode

            let direct = fx.store.commanderCreate(
                caller: fx.chief.id.uuidString,
                name: "直接建-\(mode)",
                dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: nil], generalDefault: "auto")
            )
            XCTAssertEqual(direct.reply["ok"] as? Bool, true)
            XCTAssertEqual(direct.conversation?.permissionMode, mode)
            XCTAssertEqual(direct.reply["permissionMode"] as? String, mode)
            XCTAssertEqual(direct.reply["permissionSource"] as? String, "預設（跟建立者）")
            XCTAssertNil(direct.reply["permissionMismatchWarning"])

            let viaEngine = fx.store.commanderCreateEngine(
                caller: fx.chief.id.uuidString,
                name: "引擎建-\(mode)",
                engine: "claude",
                dir: nil,
                project: nil,
                model: nil,
                effort: nil,
                mcp: nil,
                topic: nil,
                permissionOverrides: .init(engineDefaults: [.claude: nil], generalDefault: "auto")
            )
            XCTAssertEqual(viaEngine.reply["ok"] as? Bool, true)
            XCTAssertEqual(viaEngine.conversation?.permissionMode, mode)
            XCTAssertEqual(viaEngine.reply["permissionSource"] as? String, "預設（跟建立者）")
        }

        // (2) 總指揮為 bypassPermissions、未明確指定 Claude 預設、generalDefault=auto → 不得放寬，照原有把關給 auto 並帶警告
        do {
            let fx = try makeStoreFixture()
            fx.store.conversations[0].permissionMode = "bypassPermissions"

            let res = fx.store.commanderCreate(
                caller: fx.chief.id.uuidString,
                name: "不可放寬格",
                dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: nil], generalDefault: "auto")
            )
            XCTAssertEqual(res.reply["ok"] as? Bool, true)
            XCTAssertEqual(res.conversation?.permissionMode, "auto")
            XCTAssertNotNil(res.reply["permissionMismatchWarning"], "把關後與 bypass 總指揮跨邊界應照常提示")
        }

        // (3) 明確指定 Claude 預設也不能超出總指揮的 default
        do {
            let fx = try makeStoreFixture()
            fx.store.conversations[0].permissionMode = "default"
            let explicitBypass = fx.store.commanderCreateEngine(
                caller: fx.chief.id.uuidString,
                name: "明確Bypass",
                engine: "claude",
                dir: nil,
                project: nil,
                model: nil,
                effort: nil,
                mcp: nil,
                topic: nil,
                permissionOverrides: .init(engineDefaults: [.claude: "bypassPermissions"], generalDefault: "auto")
            )
            XCTAssertEqual(explicitBypass.conversation?.permissionMode, "default")
            XCTAssertEqual(explicitBypass.reply["permissionSource"] as? String, "預設（不超過建立者上限）")
        }

        // (4) 區長（建立者）為 acceptEdits（總指揮為 auto）→ 區長建新格跟區長為 acceptEdits；區長為 bypassPermissions → 受把關給 auto
        do {
            let fx = try makeStoreFixture()
            fx.store.conversations[0].permissionMode = "auto"
            fx.store.conversations[1].permissionMode = "acceptEdits"

            let leadNew = fx.store.commanderCreate(
                caller: fx.lead.id.uuidString,
                name: "區內跟區長",
                dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: nil], generalDefault: "auto")
            )
            XCTAssertEqual(leadNew.conversation?.permissionMode, "acceptEdits")
            XCTAssertEqual(leadNew.reply["permissionSource"] as? String, "預設（跟建立者）")

            fx.store.conversations[1].permissionMode = "bypassPermissions"
            let leadCapped = fx.store.commanderCreate(
                caller: fx.lead.id.uuidString,
                name: "區內不可放寬",
                dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: nil], generalDefault: "auto")
            )
            XCTAssertEqual(leadCapped.conversation?.permissionMode, "auto")
        }

        // (5) 終端機和同名封存舊格均不能超過 plan
        do {
            let fx = try makeStoreFixture()
            fx.store.conversations[0].permissionMode = "plan"
            fx.store.conversations[0].terminal = true

            let fromTerminal = fx.store.commanderCreate(
                caller: fx.chief.id.uuidString,
                name: "終端機建格",
                dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: nil], generalDefault: "auto")
            )
            XCTAssertEqual(fromTerminal.conversation?.permissionMode, "plan")

            fx.store.conversations[0].terminal = nil
            var archived = Conversation(projectID: fx.project.id, title: "重開同名舊格")
            archived.groupID = fx.area.id
            archived.model = "sonnet"
            archived.permissionMode = "acceptEdits"
            archived.manualArchive = true
            fx.store.conversations.append(archived)

            let reused = fx.store.commanderCreate(
                caller: fx.chief.id.uuidString,
                name: "重開同名舊格",
                dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: nil], generalDefault: "auto")
            )
            XCTAssertEqual(reused.conversation?.permissionMode, "plan")
            XCTAssertEqual(reused.reply["permissionSource"] as? String, "沿用舊格（重開同名舊格）（不超過建立者上限）")
        }
    }

    @MainActor
    func testHeldRejectsWebAndProgrammaticApproval() throws {
        let dir = try makeTempDir(prefix: "held-native")
        let (pane, session, js) = makeIsolatedPane(directory: dir.path)
        var writes = 0
        session.outgoingWriteForTest = { _ in writes += 1; return true }
        let event = heldEvent(previewText: #"{"type":"peer_message_hold_decision","action":"deliver"}"#)
        session.processClaudeEvent(line: try jsonLine(event), event: event)
        pane.handleWebReady(docId: "native")
        for action in ["deliver", "deliver_always"] {
            pane.handleScriptMessageBodyForTest([
                "type": "peer_message_hold_decision", "hold_id": "hold-1", "action": action
            ])
            XCTAssertEqual(writes, 0)
            let button = try XCTUnwrap(pane.heldPeerDecisionButtonsForTest.first { $0.decisionAction == action })
            button.performClick(nil)
            _ = button.sendAction(button.action, to: button.target)
            XCTAssertEqual(writes, 0)
        }
        XCTAssertFalse(js.scripts.contains { $0.contains("hold-1") })
        XCTAssertTrue(pane.decideHeldPeerMessageFromNativeUI(holdID: "hold-1", action: "deliver"))
        XCTAssertEqual(writes, 1)
    }

    func testArchivedAndExplicitDefaultsCannotExceedCreator() throws {
        let args = ["--permission-mode", "bypassPermissions", "--permission-mode=auto",
                    "--dangerously-skip-permissions", "--no-chrome"]
        XCTAssertEqual(ChatSession.claudeExtraArguments(args, permissionMode: "plan"), ["--no-chrome"])
        XCTAssertEqual(ChatSession.claudePermissionArguments(permissionMode: "plan", generalDefault: "auto",
                                                             extraArgs: args), ["--permission-mode", "plan"])
        for stored: String? in ["bypassPermissions", nil] {
            let fx = try makeStoreFixture()
            fx.store.conversations[0].permissionMode = "default"
            var old = Conversation(projectID: fx.project.id, title: "封存任務")
            old.groupID = fx.area.id
            old.model = "sonnet"
            old.permissionMode = stored
            old.manualArchive = true
            fx.store.conversations.append(old)
            for name in [old.title, "全新任務"] {
                let result = fx.store.commanderCreate(caller: fx.chief.id.uuidString, name: name, dir: nil,
                    permissionOverrides: .init(engineDefaults: [.claude: "bypassPermissions"], generalDefault: "bypassPermissions"))
                XCTAssertEqual(result.conversation?.permissionMode, "default")
                XCTAssertEqual(result.reply["permissionMode"] as? String, "default")
                let source = try XCTUnwrap(result.reply["permissionSource"] as? String)
                XCTAssertEqual(source.hasPrefix("沿用舊格"), name == old.title)
            }
        }
    }

    func testNonClaudeAndCrossEngineCreatorCeilings() throws {
        for model in ["codex:test", "copilot:test", "agy:test"] {
            let fx = try makeStoreFixture()
            fx.store.conversations[0].model = model
            fx.store.conversations[0].permissionMode = "plan"
            let result = fx.store.commanderCreate(caller: fx.chief.id.uuidString, name: "規劃", dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: nil], generalDefault: "bypassPermissions"))
            XCTAssertEqual(result.conversation?.permissionMode, "plan")
            let caller = fx.store.permissionCreator(for: fx.store.conversations[0], generalDefault: "bypassPermissions")
            for engine in PermissionMode.Engine.settingOrder {
                XCTAssertEqual(resolveNewChatPermission(engine: engine, predecessor: nil, engineDefault: "auto",
                    generalDefault: "auto", creator: caller).mode, "plan")
            }
        }
        for engine: PermissionMode.Engine in [.agy, .copilot] {
            let creator = PermissionCreator(modelCategory: "codex", confirmedMode: "auto")
            XCTAssertEqual(resolveNewChatPermission(engine: engine, predecessor: nil, engineDefault: "auto",
                generalDefault: nil, creator: creator).mode, "acceptEdits")
        }
        XCTAssertEqual(resolveNewChatPermission(engine: .codex, predecessor: nil, engineDefault: "auto",
            generalDefault: nil, creator: PermissionCreator(modelCategory: "claude", confirmedMode: "acceptEdits")).mode, "default")
    }

    @MainActor
    func testClaudeBypassRejectionDoesNotTrapAutoCycle() throws {
        _ = NSApplication.shared
        for early in [false, true] {
            let fx = try makeStoreFixture()
            fx.store.conversations[0].permissionMode = "auto"
            let workspace = Workspace(store: fx.store, theme: makeTestTheme())
            let pane = try XCTUnwrap(workspace.pane(for: fx.store.conversations[0]) as? ChatPane)
            pane.loadWebPageForTest = { _, _, _ in }
            pane.jsEvaluatorForTest = { _ in }
            pane.skipPermissionConfirmationForTest()
            let session = pane.session
            session.isRunningForTest = true
            defer { session.isRunningForTest = nil }
            var modes: [String] = []
            var ids: [String] = []
            session.outgoingWriteForTest = { obj in
                guard let req = obj["request"] as? [String: Any],
                      req["subtype"] as? String == "set_permission_mode",
                      let mode = req["mode"] as? String, let id = obj["request_id"] as? String else { return false }
                modes.append(mode)
                ids.append(id)
                return true
            }
            func reply(_ id: String, _ subtype: String) throws {
                let event: [String: Any] = ["type": "control_response", "response": ["request_id": id, "subtype": subtype]]
                session.processClaudeEvent(line: try jsonLine(event), event: event)
            }
            func pick(_ mode: String) throws {
                let menu = try XCTUnwrap(pane.inputBar.modeButton.menu)
                let index = try XCTUnwrap(menu.items.firstIndex { ($0.representedObject as? String) == mode })
                menu.performActionForItem(at: index)
            }
            func check(_ mode: String) {
                XCTAssertEqual(session.permissionMode, mode)
                XCTAssertEqual(pane.inputBar.permissionMode, mode)
                XCTAssertEqual(fx.store.conversation(fx.chief.id)?.permissionMode, mode)
                let checked = pane.inputBar.modeButton.menu?.items.filter { $0.state == .on }
                XCTAssertEqual(checked?.compactMap { $0.representedObject as? String }, [mode])
            }
            // 略過原生確認視窗，從確認後送出的同一筆請求開始。
            XCTAssertFalse(session.setPermissionMode("bypassPermissions"))
            check("auto")
            let first = try XCTUnwrap(ids.first)
            if early {
                pane.cycleMode()
                XCTAssertEqual(fx.store.pendingPermissionModes[fx.chief.id], "default")
                XCTAssertEqual(modes.count, 1)
            }
            try reply(first, "error")
            check("auto")
            if !early { pane.cycleMode() }
            XCTAssertEqual(modes, ["bypassPermissions", "default"])
            try reply(first, "success")
            check("auto")
            try reply(try XCTUnwrap(ids.last), "success")
            check("default")
            XCTAssertNil(fx.store.pendingPermissionModes[fx.chief.id])
            for mode in ["acceptEdits", "plan"] {
                try pick(mode)
                XCTAssertEqual(modes.last, mode)
                try reply(try XCTUnwrap(ids.last), "success")
                check(mode)
            }
            session.outgoingWriteForTest = { _ in false }
            try pick("default")
            check("plan")
            XCTAssertNil(session.pendingPermissionMode)
            session.isRunningForTest = false
            try pick("default")
            check("default")
            XCTAssertEqual(ChatSession.claudePermissionArguments(permissionMode: session.permissionMode,
                generalDefault: "auto"), ["--permission-mode", "default"])
        }
    }

    @MainActor
    func testClaudePendingUsesLaunchModeUntilConfirmed() throws {
        let dir = try makeTempDir(prefix: "launch-mode")
        let cases = [("plan", "default"), ("default", "acceptEdits"),
                     ("unknown", "plan"), ("auto", "acceptEdits")]
        for (launch, target) in cases {
            try check(launch, target, "success")
            try check(launch, target, "error")
        }

        func check(_ launch: String, _ target: String, _ result: String) throws {
            let session = ChatSession(claudeSession: UUID(), directory: dir.path)
            session.isRunningForTest = true
            defer { session.isRunningForTest = nil }
            session.recordLaunchMode(launch)
            var sent: [String] = []
            var id: String?
            var errors = 0
            session.onPermissionModeError = { _ in errors += 1 }
            session.outgoingWriteForTest = { obj in
                guard let request = obj["request"] as? [String: Any],
                      let mode = request["mode"] as? String else { return false }
                sent.append(mode)
                id = obj["request_id"] as? String
                return true
            }
            XCTAssertFalse(session.setPermissionMode("bypassPermissions"))
            XCTAssertFalse(session.setPermissionMode(target))
            XCTAssertNil(session.permissionMode)
            XCTAssertEqual(session.pendingPermissionMode, target)
            XCTAssertEqual(errors, 0)
            XCTAssertEqual(sent, ["bypassPermissions"])
            func reply(_ subtype: String) throws {
                let response = ["request_id": try XCTUnwrap(id), "subtype": subtype]
                id = nil
                let event: [String: Any] = ["type": "control_response", "response": response]
                session.processClaudeEvent(line: try jsonLine(event), event: event)
            }
            try reply(result)
            XCTAssertEqual(errors, result == "error" ? 1 : 0)
            // 放寬失敗時，只有 auto → acceptEdits 能確認是收緊。
            if result == "success" || launch == "auto" {
                XCTAssertEqual(sent, ["bypassPermissions", target])
                XCTAssertEqual(session.pendingPermissionMode, target)
                try reply("success")
                XCTAssertEqual(session.permissionMode, target)
            } else {
                XCTAssertEqual(sent, ["bypassPermissions"])
                XCTAssertEqual(session.confirmedMode, launch)
            }
            XCTAssertNil(session.pendingPermissionMode)
        }
    }

    @MainActor
    func testClaudeSystemTighteningOverridesQueuedMode() throws {
        let dir = try makeTempDir(prefix: "system-mode")
        let (pane, session, _) = makeIsolatedPane(directory: dir.path)
        pane.skipPermissionConfirmationForTest()
        session.recordLaunchMode("auto")
        session.isRunningForTest = true
        defer { session.isRunningForTest = nil }
        var ids: [String] = []
        session.outgoingWriteForTest = { obj in
            guard let id = obj["request_id"] as? String else { return false }
            ids.append(id)
            return true
        }
        pane.cycleMode()
        XCTAssertEqual(session.pendingPermissionMode, "bypassPermissions")
        XCTAssertEqual(pane.inputBar.permissionMode, "auto")
        XCTAssertFalse(pane.inputBar.modeAppliesAfterTurn)
        XCTAssertFalse(session.setPermissionMode("acceptEdits"))
        for mode in ["acceptEdits", "plan"] {
            let event = ["type": "system", "subtype": "status", "permissionMode": mode]
            session.processClaudeEvent(line: try jsonLine(event), event: event)
            XCTAssertEqual(session.permissionMode, mode)
            XCTAssertEqual(pane.inputBar.permissionMode, mode)
        }
        let response = ["request_id": try XCTUnwrap(ids.first), "subtype": "error"]
        let reply: [String: Any] = ["type": "control_response", "response": response]
        session.processClaudeEvent(line: try jsonLine(reply), event: reply)
        XCTAssertEqual(ids.count, 1)
        XCTAssertNil(session.pendingPermissionMode)
    }

    @MainActor
    func testSettingTimeoutAndEngineSwitch() throws {
        let dir = try makeTempDir(prefix: "settings-timeout")
        let session = ChatSession(claudeSession: UUID(), directory: dir.path)
        session.isRunningForTest = true
        defer { session.isRunningForTest = nil }
        session.model = "old"
        var failures = 0
        var timers: [() -> Void] = []
        session.scheduleSettingTimeoutForTest = { seconds, fire in
            XCTAssertEqual(seconds, 30)
            timers.append(fire)
        }
        var ids: [String] = []
        session.onModelChangeFailed = { failures += 1 }
        session.outgoingWriteForTest = { obj in
            guard let id = obj["request_id"] as? String else { return false }
            ids.append(id)
            return true
        }
        session.setModel("new")
        let expireFirst = try XCTUnwrap(timers.first)
        expireFirst()
        XCTAssertEqual(session.model, "old")
        XCTAssertEqual(failures, 1)
        session.setModel("next")
        XCTAssertEqual(ids.count, 2)
        expireFirst()
        XCTAssertEqual(session.model, "next")
        var saved: [Bool] = []
        session.saveDefaultEffort("high") { saved.append($0) }
        XCTAssertEqual(ids.count, 3)
        XCTAssertTrue(saved.isEmpty)
        session.terminate(reason: .switchModel)
        for fire in timers { fire() }
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(saved, [false])
        session.setModel("again")
        XCTAssertEqual(ids.count, 4)
    }

    @MainActor
    func testSaveDefaultEffortWriteFailureCallsBackOnce() throws {
        let dir = try makeTempDir(prefix: "effort-write")
        let session = ChatSession(claudeSession: UUID(), directory: dir.path)
        session.isRunningForTest = true
        defer { session.isRunningForTest = nil }
        var id: String?
        var results: [Bool] = []
        session.outgoingWriteForTest = { obj in id = obj["request_id"] as? String; return false }
        session.saveDefaultEffort("high") { results.append($0) }
        XCTAssertEqual(results, [false])
        let response = ["request_id": try XCTUnwrap(id), "subtype": "success"]
        let event: [String: Any] = ["type": "control_response", "response": response]
        session.processClaudeEvent(line: try jsonLine(event), event: event)
        XCTAssertEqual(results, [false])
    }

    @MainActor
    func testBusyAgyShowsPendingModeAndCyclesFromIt() throws {
        let dir = try makeTempDir(prefix: "agy-mode")
        let (pane, session, _) = makeIsolatedPane(directory: dir.path) {
            $0.agyModel = "test"
            $0.permissionMode = "default"
            $0.attachBusyAgyForTest(AgyBridge(session: UUID(), model: "test",
                                              transcriptURL: dir.appendingPathComponent("test.jsonl")))
        }
        pane.skipPermissionConfirmationForTest()
        for mode in ["acceptEdits", "plan", "auto", "bypassPermissions"] {
            pane.cycleMode()
            XCTAssertEqual(session.permissionMode, "default")
            XCTAssertEqual(session.pendingPermissionMode, mode)
            XCTAssertEqual(pane.inputBar.permissionMode, mode)
            XCTAssertTrue(pane.inputBar.permissionButtonText.contains(L("待生效")))
            XCTAssertTrue(pane.inputBar.permissionButtonTip.contains(L("本輪結束後套用")))
            let checked = try XCTUnwrap(pane.inputBar.modeButton.menu).items.filter { $0.state == .on }
            XCTAssertEqual(checked.compactMap { $0.representedObject as? String }, [mode])
            XCTAssertTrue(try XCTUnwrap(checked.first).title.contains(L("本輪結束後套用")))
        }
        let result = ["type": "result", "subtype": "success"]
        session.processClaudeEvent(line: try jsonLine(result), event: result)
        XCTAssertNil(session.pendingPermissionMode)
        XCTAssertEqual(session.permissionMode, "bypassPermissions")
        XCTAssertFalse(pane.inputBar.modeAppliesAfterTurn)
        XCTAssertEqual(pane.inputBar.permissionMode, "bypassPermissions")
    }

    @MainActor
    func testClaudeModelErrorAndEffortWriteFailure() throws {
        let dir = try makeTempDir(prefix: "settings-error")
        let (pane, session, _) = makeIsolatedPane(directory: dir.path)
        session.model = "old"
        session.effort = "low"
        session.isRunningForTest = true
        defer { session.isRunningForTest = nil }
        var id: String?
        var stored: String?
        pane.onModelChange = { stored = $0 }
        session.outgoingWriteForTest = { obj in
            id = obj["request_id"] as? String
            return true
        }
        pane.selectModelFromMenu("new")
        let response = ["request_id": try XCTUnwrap(id), "subtype": "error"]
        let event: [String: Any] = ["type": "control_response", "response": response]
        session.processClaudeEvent(line: try jsonLine(event), event: event)
        XCTAssertEqual(session.model, "old")
        XCTAssertEqual(stored, "old")
        session.outgoingWriteForTest = { _ in false }
        pane.selectModelFromMenu("other")
        XCTAssertEqual(stored, "old")
        pane.applyEffort("high")
        XCTAssertEqual(session.effort, "low")
    }

    @MainActor
    func testClaudePendingModeUsesStricterUntilAcknowledged() throws {
        _ = NSApplication.shared
        let fx = try makeStoreFixture()
        fx.store.conversations[0].permissionMode = "default"
        let workspace = Workspace(store: fx.store, theme: makeTestTheme())
        let pane = try XCTUnwrap(workspace.pane(for: fx.store.conversations[0]) as? ChatPane)
        pane.loadWebPageForTest = { _, _, _ in }
        pane.jsEvaluatorForTest = { _ in }
        let session = pane.session
        session.isRunningForTest = true
        defer { session.isRunningForTest = nil }
        var requests: [String] = []
        session.outgoingWriteForTest = { obj in
            if let id = obj["request_id"] as? String { requests.append(id) }
            return true
        }
        func create(_ name: String) -> String? {
            fx.store.commanderCreate(caller: fx.chief.id.uuidString, name: name, dir: nil,
                permissionOverrides: .init(engineDefaults: [.claude: "bypassPermissions"],
                                           generalDefault: "bypassPermissions")).conversation?.permissionMode
        }
        func reply(_ subtype: String) throws {
            let id = try XCTUnwrap(requests.last)
            let event: [String: Any] = ["type": "control_response", "response": ["request_id": id, "subtype": subtype]]
            session.processClaudeEvent(line: try jsonLine(event), event: event)
        }
        XCTAssertFalse(session.setPermissionMode("bypassPermissions"))
        XCTAssertEqual(session.permissionMode, "default")
        XCTAssertEqual(fx.store.pendingPermissionModes[fx.chief.id], "bypassPermissions")
        let early: [String: Any] = ["type": "system", "subtype": "status", "permissionMode": "bypassPermissions"]
        session.processClaudeEvent(line: try jsonLine(early), event: early)
        XCTAssertEqual(fx.store.conversation(fx.chief.id)?.permissionMode, "default")
        XCTAssertEqual(create("等待放寬"), "default")
        try reply("error")
        XCTAssertEqual(create("放寬被拒"), "default")
        XCTAssertFalse(session.setPermissionMode("bypassPermissions"))
        try reply("success")
        XCTAssertEqual(create("已確認"), "bypassPermissions")
        XCTAssertFalse(session.setPermissionMode("plan"))
        XCTAssertFalse(session.setPermissionMode("auto"))
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(create("等待收緊"), "plan")
        try reply("success")
        XCTAssertNil(fx.store.pendingPermissionModes[fx.chief.id])
        XCTAssertEqual(create("已收緊"), "plan")
        fx.store.conversations[0].permissionMode = nil
        session.onLaunchPermissionMode?("default")
        XCTAssertEqual(create("啟動後才改預設"), "default")
    }

    @MainActor
    func testIncompleteHeldResponsesRestoreDrop() throws {
        let dir = try makeTempDir(prefix: "held-invalid")
        let (pane, session, _) = makeIsolatedPane(directory: dir.path)
        var requestID = ""
        session.outgoingWriteForTest = { requestID = $0["request_id"] as? String ?? ""; return true }
        let held = heldEvent()
        session.processClaudeEvent(line: try jsonLine(held), event: held)
        for body: [String: String]? in [nil, [:], ["outcome": "unknown"]] {
            XCTAssertTrue(pane.decideHeldPeerMessageFromNativeUI(holdID: "hold-1", action: "deliver"))
            session.processClaudeEvent(line: try jsonLine(held), event: held)
            XCTAssertEqual(pane.pendingHeldPeerItemsForTest.first?.isSubmitting, true)
            var response: [String: Any] = ["request_id": requestID, "subtype": "success"]
            response["response"] = body
            let event: [String: Any] = ["type": "control_response", "response": response]
            session.processClaudeEvent(line: try jsonLine(event), event: event)
            let item = try XCTUnwrap(pane.pendingHeldPeerItemsForTest.first)
            XCTAssertTrue(item.statusIsError)
            XCTAssertTrue(item.canClickDrop)
        }
        XCTAssertTrue(pane.decideHeldPeerMessageFromNativeUI(holdID: "hold-1", action: "drop"))
    }

    @MainActor
    func testHeldQueueAndFailureSurviveWebRebuild() throws {
        let dir = try makeTempDir(prefix: "held-rebuild")
        let (pane, session, js) = makeIsolatedPane(directory: dir.path)
        var requestID = ""
        session.outgoingWriteForTest = { requestID = $0["request_id"] as? String ?? ""; return true }
        let held = heldEvent()
        session.processClaudeEvent(line: try jsonLine(held), event: held)
        pane.handleWebReady(docId: "first")
        let web = try XCTUnwrap(pane.webForTest)
        for action in ["deliver", "drop"] {
            XCTAssertTrue(pane.decideHeldPeerMessageFromNativeUI(holdID: "hold-1", action: action))
            pane.webViewWebContentProcessDidTerminate(web)
            var response: [String: Any] = ["request_id": requestID]
            if action == "deliver" {
                response["subtype"] = "success"
                response["response"] = ["outcome": "waiting"]
            } else {
                response["subtype"] = "error"
                response["error"] = "拒絕失敗"
            }
            let event: [String: Any] = ["type": "control_response", "response": response]
            session.processClaudeEvent(line: try jsonLine(event), event: event)
            pane.handleWebReady(docId: action)
            let item = try XCTUnwrap(pane.pendingHeldPeerItemsForTest.first)
            XCTAssertEqual(item.phase, .waitingForQueue)
            XCTAssertEqual(item.errorMessage, action == "drop" ? "拒絕失敗" : nil)
            XCTAssertTrue(item.canClickDrop)
            XCTAssertFalse(pane.decideHeldPeerMessageFromNativeUI(holdID: "hold-1", action: "deliver"))
            XCTAssertFalse(pane.decideHeldPeerMessageFromNativeUI(holdID: "hold-1", action: "deliver_always"))
            XCTAssertFalse(js.scripts.contains { $0.contains("hold-1") })
        }
    }
}
