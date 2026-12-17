import AppKit
import Foundation
import XCTest
@testable import Workbench

final class Health0917GraphTests: XCTestCase {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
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

    private func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private func writeJSONL(_ objects: [[String: Any]], to url: URL) throws {
        let lines = try objects.map { obj -> String in
            let data = try JSONSerialization.data(withJSONObject: obj, options: [])
            return String(decoding: data, as: UTF8.self)
        }
        let body = lines.joined(separator: "\n") + "\n"
        try Data(body.utf8).write(to: url, options: .atomic)
    }

    // MARK: - #10：對話紀錄超過 64 KB 且 dispatchDate 缺 fallback 時，進行中派工箭頭與工作卡不應消失

    func testH10_activeDispatchSurvivesTranscriptOver64KBAndMissingScanTimestamp() throws {
        let tmpDir = try makeTempDir("health-h10")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let stateDir = tmpDir.appendingPathComponent("state", isDirectory: true)
        let projDir = tmpDir.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)

        let store = Store(directory: stateDir)
        let workspace = Workspace(store: store, theme: makeTestTheme())

        let root = ConvGroup(name: "總指揮組")
        let area = ConvGroup(name: "施工班", parentID: root.id)
        let project = Project(name: "proj", path: projDir.path, groupID: root.id)

        let now = Date()
        let dispatchAt = now.addingTimeInterval(-180)

        var chief = Conversation(projectID: project.id, title: "總指揮")
        chief.groupID = root.id
        chief.renamed = true

        var worker = Conversation(projectID: project.id, title: "施工-sonnet")
        worker.groupID = area.id
        worker.renamed = true
        worker.commanderDispatches = [
            CommanderDispatch(
                messageID: "disp-h10-1",
                assignerID: chief.id,
                sequence: 1,
                started: true,
                state: .running,
                createdAt: dispatchAt,
                excerpt: "實作關聯圖派工箭頭"
            )
        ]

        let session = SessionLayout(
            name: "總指揮",
            windows: [],
            current: nil,
            area: nil,
            groups: [root.id],
            chief: chief.id
        )

        store.groups = [root, area]
        store.projects = [project]
        store.conversations = [chief, worker]
        store.sessions = [session]

        let areas = store.areaNodes(session)
        let live = [chief, worker]
        let workerID = worker.id

        // 構造超過 64 KB 的真實對話 JSONL：開頭是派工訊息，中間夾大量 Read tool_use／tool_result 把派工訊息擠出檔尾 64 KB
        let largeTranscriptURL = tmpDir.appendingPathComponent("worker-large.jsonl")
        var entries: [[String: Any]] = [
            [
                "type": "user",
                "timestamp": isoString(dispatchAt),
                "message": [
                    "role": "user",
                    "content": "〔來自總指揮「總指揮」〕\n實作關聯圖派工箭頭。請補齊測試。"
                ]
            ]
        ]
        let payload = String(repeating: "x", count: 1024)
        for idx in 0..<80 {
            let tTool = dispatchAt.addingTimeInterval(Double(idx + 1))
            entries.append([
                "type": "assistant",
                "timestamp": isoString(tTool),
                "message": [
                    "role": "assistant",
                    "content": [[
                        "type": "tool_use",
                        "id": "toolu_read_\(idx)",
                        "name": "Read",
                        "input": ["file_path": "/tmp/File\(idx).swift"]
                    ]]
                ]
            ])
            entries.append([
                "type": "user",
                "timestamp": isoString(tTool.addingTimeInterval(0.2)),
                "message": [
                    "role": "user",
                    "content": [[
                        "type": "tool_result",
                        "tool_use_id": "toolu_read_\(idx)",
                        "content": payload
                    ]]
                ]
            ])
        }
        entries.append([
            "type": "assistant",
            "timestamp": isoString(now.addingTimeInterval(-5)),
            "message": [
                "role": "assistant",
                "content": [[
                    "type": "tool_use",
                    "id": "toolu_edit_final",
                    "name": "Edit",
                    "input": ["file_path": "/tmp/ChatGraph.swift"]
                ]]
            ]
        ])
        try writeJSONL(entries, to: largeTranscriptURL)

        let fileSize = try XCTUnwrap(
            (try largeTranscriptURL.resourceValues(forKeys: [.fileSizeKey])).fileSize
        )
        XCTAssertGreaterThan(fileSize, 65536, "前置條件：測試紀錄檔必須超過 64 KB，將派工訊息擠出 64 KB 檔尾")

        let step = CollabStep(
            id: "step-1",
            text: "實作關聯圖派工箭頭",
            owner: worker.title,
            state: "doing",
            at: isoString(dispatchAt)
        )
        let goal = CollabGoal(
            id: "goal-1",
            title: "關聯圖派工",
            done: nil,
            status: "active",
            by: nil,
            at: nil,
            doneAt: nil,
            steps: [step],
            autoApproved: nil
        )

        func makeBaseNodes() -> [GraphNodeInfo] {
            [
                GraphNodeInfo(id: chief.id, kind: .center, title: chief.title, parent: nil, state: .idle, context: nil, placed: true, hue: 0),
                GraphNodeInfo(id: area.id, kind: .area, title: area.name, parent: chief.id, state: .idle, context: nil, placed: true, hue: 0.1, rawTitle: area.name, areaGroupID: area.id),
                GraphNodeInfo(id: worker.id, kind: .chat, title: worker.title, parent: area.id, state: .working, context: nil, placed: true, hue: 0.1)
            ]
        }

        // 情境 1：有 collab.json 步驟＋進行中 dispatchRecord，但對話紀錄 > 64 KB
        let trackerWithGoal = GraphAssignmentTracker()
        trackerWithGoal.goalsProvider = { [goal] }
        trackerWithGoal.transcriptURLProvider = { conv, _ in conv.id == workerID ? largeTranscriptURL : nil }
        var outWithGoal = makeBaseNodes()
        trackerWithGoal.enrich(&outWithGoal, session: session, areas: areas, live: live, centerID: chief.id, chief: chief, store: store, workspace: workspace, now: now)
        let assignWithGoal = try XCTUnwrap(
            outWithGoal.first(where: { $0.id == workerID })?.assignment,
            "有 collab 步驟與進行中派工紀錄時應產生工作分配"
        )
        XCTAssertTrue(assignWithGoal.activeDispatch, "對話紀錄超過 64 KB 時，進行中的派工箭頭不應中途消失")
        XCTAssertNil(assignWithGoal.dispatchClosedReason, "進行中的派工不應誤報「超過 24 小時或沒有派工時間」")
        XCTAssertEqual(assignWithGoal.assignerID, chief.id)
        XCTAssertEqual(assignWithGoal.stage, .working)

        // 情境 2：未登錄於 collab.json，僅有進行中 dispatchRecord 與 > 64 KB 對話紀錄
        let trackerNoGoal = GraphAssignmentTracker()
        trackerNoGoal.goalsProvider = { [] }
        trackerNoGoal.transcriptURLProvider = { conv, _ in conv.id == workerID ? largeTranscriptURL : nil }
        var outNoGoal = makeBaseNodes()
        trackerNoGoal.enrich(&outNoGoal, session: session, areas: areas, live: live, centerID: chief.id, chief: chief, store: store, workspace: workspace, now: now)
        let assignNoGoal = try XCTUnwrap(
            outNoGoal.first(where: { $0.id == workerID })?.assignment,
            "未登錄於 collab.json 且對話紀錄超過 64 KB 時，進行中的派工工作卡不應整個消失"
        )
        XCTAssertTrue(assignNoGoal.activeDispatch, "未登錄於 collab.json 且對話紀錄超過 64 KB 時，派工箭頭仍應維持活躍")
        XCTAssertNil(assignNoGoal.dispatchClosedReason)
        XCTAssertEqual(assignNoGoal.assignerID, chief.id)
        XCTAssertFalse(assignNoGoal.taskTitle.isEmpty)

        // 情境 3：紀錄檔內完全沒有派工訊息（模擬超長紀錄被截出任何掃描視窗），dispatchDate 仍應 fallback 至 dispatchRecord.createdAt／stepTime
        let tailOnlyURL = tmpDir.appendingPathComponent("worker-tail-only.jsonl")
        try writeJSONL([
            [
                "type": "assistant",
                "timestamp": isoString(now.addingTimeInterval(-5)),
                "message": [
                    "role": "assistant",
                    "content": [[
                        "type": "tool_use",
                        "id": "toolu_edit_only",
                        "name": "Edit",
                        "input": ["file_path": "/tmp/ChatGraph.swift"]
                    ]]
                ]
            ]
        ], to: tailOnlyURL)
        let trackerFallback = GraphAssignmentTracker()
        trackerFallback.goalsProvider = { [goal] }
        trackerFallback.transcriptURLProvider = { conv, _ in conv.id == workerID ? tailOnlyURL : nil }
        var outFallback = makeBaseNodes()
        trackerFallback.enrich(&outFallback, session: session, areas: areas, live: live, centerID: chief.id, chief: chief, store: store, workspace: workspace, now: now)
        let assignFallback = try XCTUnwrap(outFallback.first(where: { $0.id == workerID })?.assignment)
        XCTAssertTrue(assignFallback.activeDispatch, "掃不到派工訊息時，dispatchDate 應 fallback 至進行中的 dispatchRecord.createdAt 或 stepTime")
        XCTAssertNil(assignFallback.dispatchClosedReason)
    }

    // MARK: - #11：總指揮同時被設為區長時，RPData.graph 不應產生重複節點 ID

    @MainActor
    func testH11_chiefAssignedAsAreaLeadDoesNotProduceDuplicateNodeIDsOrCrash() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)

        let tmpDir = try makeTempDir("health-h11")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let stateDir = tmpDir.appendingPathComponent("state", isDirectory: true)
        let projDir = tmpDir.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)

        let tracker = GraphAssignmentTracker.shared
        let prevGoalsProvider = tracker.goalsProvider
        let prevTranscriptProvider = tracker.transcriptURLProvider
        tracker.goalsProvider = { [] }
        tracker.transcriptURLProvider = { _, _ in nil }
        defer {
            tracker.goalsProvider = prevGoalsProvider
            tracker.transcriptURLProvider = prevTranscriptProvider
        }

        let store = Store(directory: stateDir)
        let workspace = Workspace(store: store, theme: makeTestTheme())

        let root = ConvGroup(name: "總指揮組")
        var area = ConvGroup(name: "施工班", parentID: root.id)
        let project = Project(name: "proj", path: projDir.path, groupID: root.id)

        // 總指揮聊天室位於某區群組中，且同時被設為該區區長（例如既有區長被設為總指揮、或總指揮被移進區並持久化）
        var chief = Conversation(projectID: project.id, title: "總指揮兼區長")
        chief.groupID = area.id
        chief.renamed = true
        area.areaLeadID = chief.id

        var worker = Conversation(projectID: project.id, title: "施工成員")
        worker.groupID = area.id
        worker.renamed = true

        let session = SessionLayout(
            name: "總指揮",
            windows: [],
            current: nil,
            area: nil,
            groups: [root.id],
            chief: chief.id
        )

        store.groups = [root, area]
        store.projects = [project]
        store.conversations = [chief, worker]
        store.sessions = [session]

        XCTAssertEqual(store.currentSessionLayout?.id, session.id)

        let chiefID = chief.id
        let areaID = area.id

        let snap = try XCTUnwrap(RPData.graph(store, workspace: workspace))
        let ids = snap.nodes.map(\.id)
        XCTAssertEqual(
            Set(ids).count,
            ids.count,
            "總指揮同時為區長時，RPData.graph 不可輸出重複節點 ID（否則 ChatGraphView.apply 與 computeSpreadLayout 會因 Dictionary(uniqueKeysWithValues:) 閃退）"
        )
        XCTAssertTrue(snap.nodes.contains(where: { $0.kind == .center && $0.id == chiefID }))

        let areaNode = try XCTUnwrap(snap.nodes.first(where: { $0.kind == .area && $0.areaGroupID == areaID }))
        XCTAssertNotEqual(areaNode.id, chiefID, "區節點 ID 不可與總指揮中心節點重複")
        XCTAssertFalse(areaNode.isAreaLead, "總指揮不可同時被判定為區長")
        XCTAssertNil(areaNode.areaLeadID)

        // 僅在無重複 ID 時進一步驗證佈局與視圖套用不閃退（避免在未修前直接觸發 fatalError 中斷整個測試程序）
        if Set(ids).count == ids.count {
            let layout = ChatGraphView.computeSpreadLayout(infos: snap.nodes)
            XCTAssertEqual(layout.positions.count, snap.nodes.count)

            let view = ChatGraphView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            view.apply(snap)
            XCTAssertEqual(view.nodes.count, snap.nodes.count)
        }
    }

    // MARK: - #19：scanTranscript 應過濾 tool_result／isMeta／isSidechain／parent_tool_use_id

    func testH19_scanTranscriptIgnoresToolResultMetaAndSidechainRecords() throws {
        let tmpDir = try makeTempDir("health-h19")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let stateDir = tmpDir.appendingPathComponent("state", isDirectory: true)
        let projDir = tmpDir.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)

        let store = Store(directory: stateDir)
        let workspace = Workspace(store: store, theme: makeTestTheme())

        let root = ConvGroup(name: "總指揮組")
        let area = ConvGroup(name: "施工班", parentID: root.id)
        let project = Project(name: "proj", path: projDir.path, groupID: root.id)

        var chief = Conversation(projectID: project.id, title: "總指揮")
        chief.groupID = root.id
        chief.renamed = true

        var worker = Conversation(projectID: project.id, title: "施工-sonnet")
        worker.groupID = area.id
        worker.renamed = true

        let session = SessionLayout(
            name: "總指揮",
            windows: [],
            current: nil,
            area: nil,
            groups: [root.id],
            chief: chief.id
        )

        store.groups = [root, area]
        store.projects = [project]
        store.conversations = [chief, worker]
        store.sessions = [session]

        let areas = store.areaNodes(session)
        let live = [chief, worker]
        let workerID = worker.id
        let now = Date()
        let t0 = now.addingTimeInterval(-120)
        let t1 = now.addingTimeInterval(-60)
        let t2 = now.addingTimeInterval(-30)

        let dispatchEntry: [String: Any] = [
            "type": "user",
            "timestamp": isoString(t0),
            "message": [
                "role": "user",
                "content": "〔來自總指揮「總指揮」〕\n完成關聯圖檢查。請回報結果。"
            ]
        ]
        let finalReplyEntry: [String: Any] = [
            "type": "assistant",
            "timestamp": isoString(t1),
            "message": [
                "role": "assistant",
                "content": [[
                    "type": "text",
                    "text": "已完成關聯圖檢查，等待驗收。"
                ]]
            ]
        ]

        func resolveIdleAssignment(for lines: [[String: Any]], fileName: String) throws -> GraphAssignment? {
            let url = tmpDir.appendingPathComponent(fileName)
            try writeJSONL(lines, to: url)
            let tracker = GraphAssignmentTracker()
            tracker.goalsProvider = { [] }
            tracker.transcriptURLProvider = { conv, _ in conv.id == workerID ? url : nil }
            var out: [GraphNodeInfo] = [
                GraphNodeInfo(id: chief.id, kind: .center, title: chief.title, parent: nil, state: .idle, context: nil, placed: true, hue: 0),
                GraphNodeInfo(id: area.id, kind: .area, title: area.name, parent: chief.id, state: .idle, context: nil, placed: true, hue: 0.1, rawTitle: area.name, areaGroupID: area.id),
                GraphNodeInfo(id: worker.id, kind: .chat, title: worker.title, parent: area.id, state: .idle, context: nil, placed: true, hue: 0.1)
            ]
            tracker.enrich(&out, session: session, areas: areas, live: live, centerID: chief.id, chief: chief, store: store, workspace: workspace, now: now)
            return out.first(where: { $0.id == workerID })?.assignment
        }

        // (a1) assistant 完成文字回覆後出現 tool_result：不應清掉待驗收（.review）
        let afterToolResult = try resolveIdleAssignment(
            for: [
                dispatchEntry,
                finalReplyEntry,
                [
                    "type": "user",
                    "timestamp": isoString(t2),
                    "message": [
                        "role": "user",
                        "content": [[
                            "type": "tool_result",
                            "tool_use_id": "toolu_bg_1",
                            "content": "background output"
                        ]]
                    ]
                ]
            ],
            fileName: "h19-tool-result.jsonl"
        )
        XCTAssertEqual(afterToolResult?.stage, .review, "assistant 最終文字回覆後的 tool_result 不應把待驗收狀態清除")

        // (a2) assistant 完成文字回覆後出現 isMeta == true：不應清掉待驗收（.review）
        let afterMeta = try resolveIdleAssignment(
            for: [
                dispatchEntry,
                finalReplyEntry,
                [
                    "type": "user",
                    "isMeta": true,
                    "timestamp": isoString(t2),
                    "message": [
                        "role": "user",
                        "content": "<local-command-caveat>system note</local-command-caveat>"
                    ]
                ]
            ],
            fileName: "h19-meta.jsonl"
        )
        XCTAssertEqual(afterMeta?.stage, .review, "isMeta 系統紀錄不應視為指派者已看過而清除待驗收狀態")

        // (a3) assistant 完成文字回覆後出現 isSidechain == true／parent_tool_use_id 的 user 紀錄：不應清掉待驗收（.review）
        let afterSidechainUser = try resolveIdleAssignment(
            for: [
                dispatchEntry,
                finalReplyEntry,
                [
                    "type": "user",
                    "isSidechain": true,
                    "parent_tool_use_id": "toolu_sub_1",
                    "timestamp": isoString(t2),
                    "message": [
                        "role": "user",
                        "content": "subagent follow-up prompt"
                    ]
                ]
            ],
            fileName: "h19-sidechain-user.jsonl"
        )
        XCTAssertEqual(afterSidechainUser?.stage, .review, "isSidechain／parent_tool_use_id 的 user 紀錄不應清除主線待驗收狀態")

        // (b) 主線僅呼叫 tool_use 尚未產出最終回覆，子代理（isSidechain == true）寫入純文字 assistant 紀錄：不應提早判待驗收
        let afterSidechainAssistant = try resolveIdleAssignment(
            for: [
                dispatchEntry,
                [
                    "type": "assistant",
                    "timestamp": isoString(t1),
                    "message": [
                        "role": "assistant",
                        "content": [[
                            "type": "tool_use",
                            "id": "toolu_agent_1",
                            "name": "Agent",
                            "input": ["description": "調查細節"]
                        ]]
                    ]
                ],
                [
                    "type": "assistant",
                    "isSidechain": true,
                    "parent_tool_use_id": "toolu_agent_1",
                    "timestamp": isoString(t2),
                    "message": [
                        "role": "assistant",
                        "content": [[
                            "type": "text",
                            "text": "子代理分析完成"
                        ]]
                    ]
                ]
            ],
            fileName: "h19-sidechain-assistant.jsonl"
        )
        XCTAssertNil(afterSidechainAssistant, "子代理（isSidechain）的純文字回覆不應將尚未完成的主任務誤判為待驗收")

        // 對照組：真實後續使用者文字訊息應正常清除待驗收
        let afterRealFollowUp = try resolveIdleAssignment(
            for: [
                dispatchEntry,
                finalReplyEntry,
                [
                    "type": "user",
                    "timestamp": isoString(t2),
                    "message": [
                        "role": "user",
                        "content": "已確認，謝謝"
                    ]
                ]
            ],
            fileName: "h19-real-followup.jsonl"
        )
        XCTAssertNil(afterRealFollowUp, "真實的後續使用者訊息仍應清除待驗收狀態")
    }

    func testH19_peerMessagesMarkedIsMetaStillCountAsDispatch() throws {
        let tmpDir = try makeTempDir("health-h19-peer")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let stateDir = tmpDir.appendingPathComponent("state", isDirectory: true)
        let projDir = tmpDir.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)

        let store = Store(directory: stateDir)
        let workspace = Workspace(store: store, theme: makeTestTheme())

        let root = ConvGroup(name: "總指揮組")
        let area = ConvGroup(name: "施工班", parentID: root.id)
        let project = Project(name: "proj", path: projDir.path, groupID: root.id)

        var chief = Conversation(projectID: project.id, title: "總指揮")
        chief.groupID = root.id
        chief.renamed = true

        var worker = Conversation(projectID: project.id, title: "施工-sonnet")
        worker.groupID = area.id
        worker.renamed = true

        let session = SessionLayout(
            name: "總指揮",
            windows: [],
            current: nil,
            area: nil,
            groups: [root.id],
            chief: chief.id
        )

        store.groups = [root, area]
        store.projects = [project]
        store.conversations = [chief, worker]
        store.sessions = [session]

        let areas = store.areaNodes(session)
        let live = [chief, worker]
        let workerID = worker.id
        let now = Date()
        let t0 = now.addingTimeInterval(-120)
        let t1 = now.addingTimeInterval(-60)
        let t2 = now.addingTimeInterval(-30)

        let peerDispatchContent = """
        Another Claude session sent a message:
        <cross-session-message from="session-codenv-1" from-name="codenv" timestamp="\(isoString(t0))">
        〔來自總指揮「codenv」〕完成關聯圖 peer 派工檢查。請補齊驗證並回報結果。
        </cross-session-message>

        Use SendMessage to reply if needed.
        """
        let peerDispatchEntry: [String: Any] = [
            "type": "user",
            "isMeta": true,
            "isSidechain": false,
            "origin": [
                "kind": "peer",
                "from": "session-codenv-1",
                "fromName": "codenv"
            ],
            "timestamp": isoString(t0),
            "message": [
                "role": "user",
                "content": peerDispatchContent
            ]
        ]
        let finalReplyEntry: [String: Any] = [
            "type": "assistant",
            "timestamp": isoString(t1),
            "message": [
                "role": "assistant",
                "content": [[
                    "type": "text",
                    "text": "已完成關聯圖 peer 派工檢查，等待驗收。"
                ]]
            ]
        ]
        let peerFollowUpContent = """
        Another Claude session sent a message:
        <cross-session-message from="session-codenv-1" from-name="codenv" timestamp="\(isoString(t2))">
        已確認驗收，謝謝。
        </cross-session-message>

        Use SendMessage to reply if needed.
        """
        let peerFollowUpEntry: [String: Any] = [
            "type": "user",
            "isMeta": true,
            "isSidechain": false,
            "origin": [
                "kind": "peer",
                "from": "session-codenv-1",
                "fromName": "codenv"
            ],
            "timestamp": isoString(t2),
            "message": [
                "role": "user",
                "content": peerFollowUpContent
            ]
        ]

        func resolveAssignment(for lines: [[String: Any]], state: RPState, fileName: String) throws -> GraphAssignment? {
            let url = tmpDir.appendingPathComponent(fileName)
            try writeJSONL(lines, to: url)
            let tracker = GraphAssignmentTracker()
            tracker.goalsProvider = { [] }
            tracker.transcriptURLProvider = { conv, _ in conv.id == workerID ? url : nil }
            var out: [GraphNodeInfo] = [
                GraphNodeInfo(id: chief.id, kind: .center, title: chief.title, parent: nil, state: .idle, context: nil, placed: true, hue: 0),
                GraphNodeInfo(id: area.id, kind: .area, title: area.name, parent: chief.id, state: .idle, context: nil, placed: true, hue: 0.1, rawTitle: area.name, areaGroupID: area.id),
                GraphNodeInfo(id: worker.id, kind: .chat, title: worker.title, parent: area.id, state: state, context: nil, placed: true, hue: 0.1)
            ]
            tracker.enrich(&out, session: session, areas: areas, live: live, centerID: chief.id, chief: chief, store: store, workspace: workspace, now: now)
            return out.first(where: { $0.id == workerID })?.assignment
        }

        // (a) 跨聊天室（SendMessage）帶 isMeta: true 與 origin.kind == "peer" 的派工訊息應正常偵測寄件者與第一句，且不可混入包裝標籤
        let workingDispatchResult = try resolveAssignment(
            for: [peerDispatchEntry],
            state: .working,
            fileName: "h19-peer-dispatch.jsonl"
        )
        let workingDispatch = try XCTUnwrap(
            workingDispatchResult,
            "origin.kind == peer 的 isMeta user 派工紀錄不可被跳過"
        )
        XCTAssertEqual(workingDispatch.assignerName, "總指揮「codenv」", "應自 peer 派工訊息解析出寄件者名稱")
        XCTAssertEqual(workingDispatch.taskTitle, "完成關聯圖 peer 派工檢查", "應正確擷取派工第一句且不混入包裝標籤")
        XCTAssertFalse(workingDispatch.taskTitle.contains("Another Claude session"), "派工第一句不可混入包裝前言")
        XCTAssertFalse(workingDispatch.taskTitle.contains("<cross-session-message"), "派工第一句不可混入開始包裝標籤")
        XCTAssertFalse(workingDispatch.taskTitle.contains("</cross-session-message>"), "派工第一句不可混入結束包裝標籤")

        // 無句號結尾時也不可把換行後的 </cross-session-message> 混入第一句
        let peerSingleLineContent = """
        Another Claude session sent a message:
        <cross-session-message from="session-codenv-1" from-name="codenv" timestamp="\(isoString(t0))">
        〔來自總指揮「codenv」〕修正 peer 派工掃描過濾
        </cross-session-message>

        Use SendMessage to reply if needed.
        """
        let peerSingleLineEntry: [String: Any] = [
            "type": "user",
            "isMeta": true,
            "isSidechain": false,
            "origin": [
                "kind": "peer",
                "from": "session-codenv-1",
                "fromName": "codenv"
            ],
            "timestamp": isoString(t0),
            "message": [
                "role": "user",
                "content": peerSingleLineContent
            ]
        ]
        let singleLineDispatchResult = try resolveAssignment(
            for: [peerSingleLineEntry],
            state: .working,
            fileName: "h19-peer-dispatch-no-punct.jsonl"
        )
        let singleLineDispatch = try XCTUnwrap(
            singleLineDispatchResult,
            "無句號結尾的 peer 派工訊息也應正確偵測"
        )
        XCTAssertEqual(singleLineDispatch.assignerName, "總指揮「codenv」")
        XCTAssertEqual(singleLineDispatch.taskTitle, "修正 peer 派工掃描過濾")
        XCTAssertFalse(singleLineDispatch.taskTitle.contains("</cross-session-message>"), "無句號結尾時派工第一句仍不可混入結束包裝標籤")

        // 前置確認：工作者完成純文字回覆進入閒置後，應進入待驗收（.review）
        let waitingReviewResult = try resolveAssignment(
            for: [peerDispatchEntry, finalReplyEntry],
            state: .idle,
            fileName: "h19-peer-review.jsonl"
        )
        let waitingReview = try XCTUnwrap(
            waitingReviewResult,
            "工作者完成 peer 派工並閒置後應進入待驗收狀態"
        )
        XCTAssertEqual(waitingReview.stage, .review)
        XCTAssertEqual(waitingReview.assignerName, "總指揮「codenv」")
        XCTAssertEqual(waitingReview.taskTitle, "完成關聯圖 peer 派工檢查")

        // (b) 工作者完成後，指派者再以 isMeta: true 且 origin.kind == "peer" 訊息回覆時，應解除待驗收
        let afterPeerFollowUp = try resolveAssignment(
            for: [peerDispatchEntry, finalReplyEntry, peerFollowUpEntry],
            state: .idle,
            fileName: "h19-peer-followup.jsonl"
        )
        XCTAssertNil(afterPeerFollowUp, "指派者於工作者完成後以 peer 訊息回覆時，應解除待驗收狀態")

        // 邊界確認：isSidechain == true 的 peer 訊息與非 peer 的 isMeta 訊息仍應被跳過，不解除待驗收
        let peerSidechainFollowUp: [String: Any] = [
            "type": "user",
            "isMeta": true,
            "isSidechain": true,
            "origin": [
                "kind": "peer",
                "from": "session-codenv-1",
                "fromName": "codenv"
            ],
            "timestamp": isoString(t2),
            "message": [
                "role": "user",
                "content": peerFollowUpContent
            ]
        ]
        let afterPeerSidechain = try resolveAssignment(
            for: [peerDispatchEntry, finalReplyEntry, peerSidechainFollowUp],
            state: .idle,
            fileName: "h19-peer-sidechain.jsonl"
        )
        XCTAssertEqual(afterPeerSidechain?.stage, .review, "帶 isSidechain: true 的 peer 訊息仍應照舊跳過")

        let nonPeerMetaFollowUp: [String: Any] = [
            "type": "user",
            "isMeta": true,
            "isSidechain": false,
            "origin": [
                "kind": "system"
            ],
            "timestamp": isoString(t2),
            "message": [
                "role": "user",
                "content": "<local-command-caveat>system note</local-command-caveat>"
            ]
        ]
        let afterNonPeerMeta = try resolveAssignment(
            for: [peerDispatchEntry, finalReplyEntry, nonPeerMetaFollowUp],
            state: .idle,
            fileName: "h19-non-peer-meta.jsonl"
        )
        XCTAssertEqual(afterNonPeerMeta?.stage, .review, "非 peer 的 isMeta 紀錄仍應跳過")
    }

    // MARK: - #25：重置 hover、切換總指揮、隱藏圖表或按 Esc 時，應取消／收起 ChatInfoCard.shared

    @MainActor
    func testH25_hoverResetHideAndEscapeCancelChatInfoCard() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)

        let tmpDir = try makeTempDir("health-h25")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let stateDir = tmpDir.appendingPathComponent("state", isDirectory: true)
        let projDir = tmpDir.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)

        let prevDelay = ChatInfoCard.delay
        let prevSelectedChat = RightPanelModel.shared.selectedChat
        let tracker = GraphAssignmentTracker.shared
        let prevGoalsProvider = tracker.goalsProvider
        let prevTranscriptProvider = tracker.transcriptURLProvider
        ChatInfoCard.delay = 0.03
        ChatInfoCard.shared.cancel()
        tracker.goalsProvider = { [] }
        tracker.transcriptURLProvider = { _, _ in nil }
        defer {
            ChatInfoCard.shared.cancel()
            ChatInfoCard.delay = prevDelay
            RightPanelModel.shared.selectedChat = prevSelectedChat
            tracker.goalsProvider = prevGoalsProvider
            tracker.transcriptURLProvider = prevTranscriptProvider
        }

        let store = Store(directory: stateDir)
        let workspace = Workspace(store: store, theme: makeTestTheme())

        let groupA = ConvGroup(name: "CmdA")
        let groupB = ConvGroup(name: "CmdB")
        let project = Project(name: "proj", path: projDir.path, groupID: groupA.id)

        var chiefA = Conversation(projectID: project.id, title: "總指揮A")
        chiefA.groupID = groupA.id
        chiefA.model = "claude-sonnet-5-5"
        chiefA.permissionMode = "default"
        chiefA.renamed = true

        var workerA = Conversation(projectID: project.id, title: "施工室A")
        workerA.groupID = groupA.id
        workerA.model = "claude-sonnet-5-5"
        workerA.permissionMode = "default"
        workerA.renamed = true

        var chiefB = Conversation(projectID: project.id, title: "總指揮B")
        chiefB.groupID = groupB.id
        chiefB.model = "claude-sonnet-5-5"
        chiefB.permissionMode = "default"
        chiefB.renamed = true

        let sessionA = SessionLayout(name: "總指揮A", windows: [], current: nil, area: nil, groups: [groupA.id], chief: chiefA.id)
        let sessionB = SessionLayout(name: "總指揮B", windows: [], current: nil, area: nil, groups: [groupB.id], chief: chiefB.id)

        store.groups = [groupA, groupB]
        store.projects = [project]
        store.conversations = [chiefA, workerA, chiefB]
        store.sessions = [sessionA, sessionB]

        let snapA = GraphSnapshot(
            sessionID: sessionA.id,
            name: sessionA.name,
            nodes: [
                GraphNodeInfo(id: chiefA.id, kind: .center, title: chiefA.title, parent: nil, state: .idle, context: nil, placed: true, hue: 0, rawTitle: chiefA.title),
                GraphNodeInfo(id: workerA.id, kind: .chat, title: workerA.title, parent: chiefA.id, state: .idle, context: nil, placed: true, hue: 0.2, rawTitle: workerA.title)
            ],
            signature: 101,
            layout: .defaults
        )
        let snapAWithoutWorker = GraphSnapshot(
            sessionID: sessionA.id,
            name: sessionA.name,
            nodes: [
                GraphNodeInfo(id: chiefA.id, kind: .center, title: chiefA.title, parent: nil, state: .idle, context: nil, placed: true, hue: 0, rawTitle: chiefA.title)
            ],
            signature: 102,
            layout: .defaults
        )
        let snapB = GraphSnapshot(
            sessionID: sessionB.id,
            name: sessionB.name,
            nodes: [
                GraphNodeInfo(id: chiefB.id, kind: .center, title: chiefB.title, parent: nil, state: .idle, context: nil, placed: true, hue: 0, rawTitle: chiefB.title)
            ],
            signature: 201,
            layout: .defaults
        )

        let win = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 420, height: 320),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        defer {
            ChatInfoCard.shared.cancel()
            win.contentView = nil
            win.close()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        @MainActor
        func withHoveredGraphView(waitForShow: Bool, _ body: @MainActor (ChatGraphView) throws -> Void) throws {
            ChatInfoCard.shared.cancel()
            let view = ChatGraphView(frame: NSRect(x: 0, y: 0, width: 420, height: 320))
            view.store = store
            view.workspace = workspace
            let contentView = try XCTUnwrap(win.contentView)
            contentView.addSubview(view)
            defer {
                view.removeFromSuperview()
                ChatInfoCard.shared.cancel()
            }
            view.apply(snapA)
            view.simulateHover(nodeTitle: workerA.title)
            if waitForShow {
                let deadline = Date().addingTimeInterval(0.35)
                while ChatInfoCard.shared.shownFor != workerA.id && Date() < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                }
                XCTAssertEqual(
                    ChatInfoCard.shared.shownFor,
                    workerA.id,
                    "前置條件：滑鼠停在無工作分配節點上滿 delay 後應顯示 ChatInfoCard"
                )
            }
            try body(view)
        }

        // 1a. 切換總指揮（apply 中 sessionChanged 分支）：尚未彈出的計時應被取消，換頁後不再彈出
        try withHoveredGraphView(waitForShow: false) { view in
            view.apply(snapB)
            RunLoop.main.run(until: Date().addingTimeInterval(0.12))
            XCTAssertNil(ChatInfoCard.shared.shownFor, "切換總指揮（sessionChanged）時應取消待彈出的 ChatInfoCard")
        }

        // 1b. 切換總指揮（apply 中 sessionChanged 分支）：已顯示的資訊卡應立刻收起
        try withHoveredGraphView(waitForShow: true) { view in
            view.apply(snapB)
            XCTAssertNil(ChatInfoCard.shared.shownFor, "切換總指揮（sessionChanged）時應收起已顯示的 ChatInfoCard")
        }

        // 2. 清空關聯圖 apply(nil)：應取消／收起 ChatInfoCard
        try withHoveredGraphView(waitForShow: true) { view in
            view.apply(nil)
            XCTAssertNil(ChatInfoCard.shared.shownFor, "apply(nil) 清空關聯圖時應取消／收起 ChatInfoCard")
        }

        // 3. 滑鼠停留的節點被移除（apply 中 index[h] == nil 分支）：應取消／收起 ChatInfoCard
        try withHoveredGraphView(waitForShow: true) { view in
            view.apply(snapAWithoutWorker)
            XCTAssertNil(ChatInfoCard.shared.shownFor, "滑鼠停留節點自關聯圖移除時應取消／收起 ChatInfoCard")
        }

        // 4. 隱藏關聯圖 viewDidHide()：應取消／收起 ChatInfoCard
        try withHoveredGraphView(waitForShow: true) { view in
            view.isHidden = true
            XCTAssertNil(ChatInfoCard.shared.shownFor, "隱藏關聯圖（viewDidHide）時應取消／收起 ChatInfoCard")
        }

        // 5. 按 Esc 觸發 onEscape（keyDown keyCode == 53）：應取消／收起 ChatInfoCard
        try withHoveredGraphView(waitForShow: true) { view in
            final class EscapeFlag { var called = false }
            let flag = EscapeFlag()
            view.onEscape = { flag.called = true }
            let escEvent = try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: win.windowNumber,
                    context: nil,
                    characters: "\u{1B}",
                    charactersIgnoringModifiers: "\u{1B}",
                    isARepeat: false,
                    keyCode: 53
                )
            )
            view.keyDown(with: escEvent)
            XCTAssertTrue(flag.called, "前置條件：Esc 應觸發 onEscape")
            XCTAssertNil(ChatInfoCard.shared.shownFor, "按 Esc 關閉關聯圖時應取消／收起 ChatInfoCard")
        }
    }
}
