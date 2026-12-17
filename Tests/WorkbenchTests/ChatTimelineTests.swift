import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import Workbench

final class ChatTimelineTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func setUp() {
        super.setUp()
        EventLog.testSink = { _, _ in }
    }

    override func tearDown() {
        EventLog.testSink = nil
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String = "timeline-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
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

    // MARK: - 1. 純邏輯：TimelineLayout 刻度排版與 y → index

    func testLayoutEmptyAndSingleItem() {
        let empty = TimelineLayout.compute(count: 0, availableHeight: 360)
        XCTAssertEqual(empty.count, 0)
        XCTAssertFalse(empty.needsScroll)
        XCTAssertNil(empty.index(at: 0))
        XCTAssertNil(empty.index(at: 12))

        let single = TimelineLayout.compute(count: 1, availableHeight: 360)
        XCTAssertFalse(single.needsScroll)
        XCTAssertEqual(single.centerY(for: 0), 12)
        XCTAssertEqual(single.index(at: 12), 0)
        XCTAssertEqual(single.index(at: 2), 0)
        XCTAssertEqual(single.index(at: 25), 0)
        XCTAssertNil(single.index(at: 80))
        XCTAssertNil(single.index(at: .nan))
        XCTAssertNil(single.index(at: .infinity))
    }

    func testLayoutSparseClampsToMaxSpacingWithoutScroll() {
        let layout = TimelineLayout.compute(count: 5, availableHeight: 360)
        XCTAssertEqual(layout.spacing, TimelineLayout.defaultMaxSpacing, accuracy: 0.001)
        XCTAssertFalse(layout.needsScroll)
        XCTAssertEqual(layout.contentHeight, 360, accuracy: 0.001)
        XCTAssertEqual(layout.centerY(for: 0), 12, accuracy: 0.001)
        XCTAssertEqual(layout.centerY(for: 4), 12 + 4 * 18, accuracy: 0.001)

        // 每個刻度中心點與中間邊界皆精準對應
        for i in 0..<5 {
            XCTAssertEqual(layout.index(at: layout.centerY(for: i)), i)
        }
        // 遠離刻度下方空白處不誤中最後一條
        XCTAssertNil(layout.index(at: 200))
    }

    func testLayoutMediumCompressesSmoothlyWithoutScroll() {
        // 30 則、高 360pt：usable = 336, 336/29 ≈ 11.586pt（介於 5 與 18 之間，不需捲軸）
        let layout = TimelineLayout.compute(count: 30, availableHeight: 360)
        XCTAssertFalse(layout.needsScroll)
        XCTAssertGreaterThan(layout.spacing, 5)
        XCTAssertLessThan(layout.spacing, 18)
        XCTAssertEqual(layout.centerY(for: 0), 12, accuracy: 0.001)
        XCTAssertEqual(layout.centerY(for: 29), 348, accuracy: 0.01)

        XCTAssertEqual(layout.index(at: 0), 0)
        XCTAssertEqual(layout.index(at: 12), 0)
        XCTAssertEqual(layout.index(at: 348), 29)
        XCTAssertEqual(layout.index(at: 358), 29)

        // 刻度之間沒有死區
        for step in stride(from: 12.0, through: 348.0, by: 1.0) {
            XCTAssertNotNil(layout.index(at: CGFloat(step)))
        }
    }

    func testLayoutDenseClampsToMinSpacing5ptAndEnablesScroll() {
        // 120 則、高 360pt：放不下，鎖定最小間距 5pt 並啟用外層捲動
        let layout = TimelineLayout.compute(count: 120, availableHeight: 360)
        XCTAssertTrue(layout.needsScroll)
        XCTAssertEqual(layout.spacing, 5, accuracy: 0.001)
        XCTAssertEqual(layout.contentHeight, 12 * 2 + 119 * 5, accuracy: 0.001)

        XCTAssertEqual(layout.index(at: 12), 0)
        XCTAssertEqual(layout.index(at: 17), 1)
        XCTAssertEqual(layout.index(at: 12 + 50 * 5), 50)
        XCTAssertEqual(layout.index(at: 12 + 119 * 5), 119)
    }

    func testHoverCardClampingWithinViewport() {
        XCTAssertEqual(TimelineLayout.hoverCardTopY(viewportY: 4, viewportHeight: 300, cardHeight: 56), 6, accuracy: 0.001)
        XCTAssertEqual(TimelineLayout.hoverCardTopY(viewportY: 150, viewportHeight: 300, cardHeight: 56), 122, accuracy: 0.001)
        XCTAssertEqual(TimelineLayout.hoverCardTopY(viewportY: 295, viewportHeight: 300, cardHeight: 56), 238, accuracy: 0.001)
    }

    // MARK: - 2. 純邏輯：TimelinePreview 剝內部標記與 40 字截斷

    func testPreviewStripsCodenvAndInternalTags() {
        let quoted = """
        幫我看這個問題

        〔codenv 引用〕使用者這則訊息是針對下面 1 則先前的訊息
        #1 我說（ref:u-1）：
        > 舊內容
        〔codenv 引用結束〕

        〔codenv 程式碼區〕main.swift
        """
        XCTAssertEqual(TimelinePreview.sanitize(quoted, role: .user), "幫我看這個問題")

        let withBash = "<bash-input>ls -la</bash-input><bash-stdout>a.txt</bash-stdout> 請幫我整理結果"
        XCTAssertEqual(TimelinePreview.sanitize(withBash, role: .user), "請幫我整理結果")

        let withReminder = "<system-reminder>internal note</system-reminder>  第一行\n\n第二行  "
        XCTAssertEqual(TimelinePreview.sanitize(withReminder, role: .assistant), "第一行 第二行")

        let withNotice = "⟦codenv-notice:12345678-1234-1234-1234-1234567890ab:begin⟧\n通知內容\n⟦codenv-notice:12345678-1234-1234-1234-1234567890ab:end⟧ 真正的訊息"
        XCTAssertEqual(TimelinePreview.sanitize(withNotice, role: .user), "真正的訊息")

        let withCarry = "最後一句\n\n〔codenv 換模型〕交接摘要與檔名"
        XCTAssertEqual(TimelinePreview.sanitize(withCarry, role: .user), "最後一句")
    }

    func testPreviewTruncatesTo40CharactersAndFallbacksForToolOnlyAssistant() {
        let longText = String(repeating: "測", count: 55)
        let clipped = TimelinePreview.sanitize(longText, role: .assistant)
        XCTAssertEqual(clipped.count, 40)
        XCTAssertTrue(clipped.hasSuffix("…"))

        let exact40 = String(repeating: "字", count: 40)
        XCTAssertEqual(TimelinePreview.sanitize(exact40, role: .user), exact40)

        XCTAssertEqual(TimelinePreview.sanitize("", role: .assistant), L("（執行工具）"))
        XCTAssertEqual(TimelinePreview.sanitize("   <system-reminder>only</system-reminder>  ", role: .assistant), L("（執行工具）"))
        XCTAssertEqual(TimelinePreview.sanitize("", role: .user), "")
    }

    // MARK: - 3. 狀態機：ChatTimelineState、HistorySearchModel 與 ChatPane 橋接

    func testTimelineStateSnapshotAndActiveTracking() {
        let state = ChatTimelineState()
        state.applySnapshot(
            rawItems: [
                ["id": "u-1", "role": "user", "preview": "第一句", "time": "早上 9:00"],
                ["id": "a-1", "role": "assistant", "preview": "", "time": "早上 9:01"],
                ["id": "u-1", "role": "user", "preview": "重複 id 應略過", "time": ""],
                ["id": "b-1", "role": "bang", "preview": "不合法角色應略過", "time": ""],
            ],
            hasMore: true,
            activeID: "u-1",
            change: .replace
        )
        XCTAssertEqual(state.items.count, 2)
        XCTAssertEqual(state.items[0].preview, "第一句")
        XCTAssertEqual(state.items[0].time, "早上 9:00")
        XCTAssertEqual(state.items[1].preview, L("（執行工具）"))
        XCTAssertEqual(state.activeIndex, 0)
        XCTAssertTrue(state.hasMore)
        XCTAssertEqual(state.lastChangeKind, .replace)

        state.setActiveID("a-1")
        XCTAssertEqual(state.activeIndex, 1)

        // 無效 ID 不應破壞既有 activeIndex
        state.setActiveID("missing")
        XCTAssertEqual(state.activeIndex, 1)

        state.reset()
        XCTAssertTrue(state.items.isEmpty)
        XCTAssertNil(state.activeIndex)
        XCTAssertFalse(state.hasMore)
    }

    func testHistorySearchModelQueryPersistenceAndModeToggle() {
        let model = HistorySearchModel()
        XCTAssertFalse(model.isShowingSearch)
        model.query = "關鍵字"
        XCTAssertTrue(model.isShowingSearch)
        model.query = "   "
        XCTAssertFalse(model.isShowingSearch)

        model.query = "測試"
        model.clear()
        XCTAssertEqual(model.query, "")
        XCTAssertFalse(model.isShowingSearch)
        XCTAssertTrue(model.hits.isEmpty)
    }

    @MainActor
    func testChatPaneScriptBridgeAndScrollToTurnAndDumpExcludesMessageText() throws {
        _ = NSApplication.shared
        let root = try makeTempDir("timeline-pane")
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let projDir = root.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)

        let store = Store(directory: stateDir)
        let proj = Project(name: "proj", path: projDir.path)
        let chatA = Conversation(projectID: proj.id, title: "對話A")
        let chatB = Conversation(projectID: proj.id, title: "對話B")
        var browserConv = Conversation(projectID: proj.id, title: "瀏覽器")
        browserConv.browser = "https://example.com"
        var termConv = Conversation(projectID: proj.id, title: "終端機")
        termConv.terminal = true
        store.projects = [proj]
        store.conversations = [chatA, chatB, browserConv, termConv]
        store.ensureLayout()

        let workspace = Workspace(store: store, theme: makeTestTheme())
        guard let paneA = workspace.pane(for: chatA) as? ChatPane,
              let paneB = workspace.pane(for: chatB) as? ChatPane else {
            return XCTFail("應建立 ChatPane")
        }
        defer {
            workspace.close(chatA.id)
            workspace.close(chatB.id)
        }

        var capturedJS: [String] = []
        paneA.loadWebPageForTest = { _, _, _ in }
        paneA.jsEvaluatorForTest = { capturedJS.append($0) }
        paneA.bangLoadHandler = { _ in [] }
        paneA.bangSaveHandler = { _, _ in }
        paneA.persistOwnActivityHandler = { _, _ in }
        paneA.ensureWeb()
        paneA.handleWebReady(docId: "doc-A")

        // 過期 docId 的回報應被忽略
        paneA.handleScriptMessageBodyForTest([
            "type": "timeline",
            "docId": "stale-doc",
            "hasMore": true,
            "activeId": "x",
            "items": [["id": "x", "role": "user", "preview": "舊文件", "time": ""]],
        ])
        XCTAssertEqual(paneA.timeline.items.count, 0)

        // 正確 docId 的回報更新時間軸
        let secretText = "機密訊息內容絕對不能出現在dump"
        paneA.handleScriptMessageBodyForTest([
            "type": "timeline",
            "docId": "doc-A",
            "hasMore": true,
            "activeId": "t-2",
            "change": "replace",
            "items": [
                ["id": "t-1", "role": "user", "preview": secretText, "time": "下午 2:10"],
                ["id": "t-2", "role": "assistant", "preview": "回覆預覽", "time": "下午 2:11"],
            ],
        ])
        XCTAssertEqual(paneA.timeline.items.count, 2)
        XCTAssertEqual(paneA.timeline.activeIndex, 1)
        XCTAssertTrue(paneA.timeline.hasMore)

        paneA.handleScriptMessageBodyForTest([
            "type": "timelineActive",
            "docId": "doc-A",
            "activeId": "t-1",
        ])
        XCTAssertEqual(paneA.timeline.activeIndex, 0)

        // 點刻度送出 wb.scrollToTurn(...)
        capturedJS.removeAll()
        paneA.scrollToTimelineTurn("t-1")
        XCTAssertEqual(capturedJS, ["wb.scrollToTurn(\"t-1\")"])

        // 切換焦點與 --dump-right 輸出檢查（不含訊息內文）
        store.show(chatA.id)
        let dumpA = RightPanelModel.historyTimelineDump(store: store, workspace: workspace, searching: false)
        XCTAssertEqual(dumpA["available"] as? Bool, true)
        XCTAssertEqual(dumpA["mode"] as? String, "timeline")
        XCTAssertEqual(dumpA["count"] as? Int, 2)
        XCTAssertEqual(dumpA["activeIndex"] as? Int, 0)
        XCTAssertEqual(dumpA["hasMore"] as? Bool, true)
        let dumpData = try JSONSerialization.data(withJSONObject: dumpA)
        let dumpString = String(decoding: dumpData, as: UTF8.self)
        XCTAssertFalse(dumpString.contains(secretText), "--dump-right 不可輸出訊息內文")
        XCTAssertFalse(dumpString.contains("回覆預覽"), "--dump-right 不可輸出訊息內文")

        // 分割窗格換焦點：從對話 A 切到對話 B，清單應換成 B（0 條）
        paneB.loadWebPageForTest = { _, _, _ in }
        store.editWindow { w in
            w.root = .split(
                vertical: false,
                ratio: 0.5,
                a: .split(vertical: true, ratio: 0.5, a: .leaf(chatA.id), b: .leaf(chatB.id)),
                b: .split(vertical: true, ratio: 0.5, a: .leaf(browserConv.id), b: .leaf(termConv.id))
            )
            w.focused = chatB.id
        }
        let dumpB = RightPanelModel.historyTimelineDump(store: store, workspace: workspace, searching: false)
        XCTAssertEqual(dumpB["available"] as? Bool, true)
        XCTAssertEqual(dumpB["count"] as? Int, 0)
        XCTAssertTrue(dumpB["activeIndex"] is NSNull)
        XCTAssertEqual(dumpB["hasMore"] as? Bool, false)

        // 換回對話 A：清單立刻回到 A（2 條）
        store.setFocus(chatA.id)
        let dumpABack = RightPanelModel.historyTimelineDump(store: store, workspace: workspace, searching: false)
        XCTAssertEqual(dumpABack["available"] as? Bool, true)
        XCTAssertEqual(dumpABack["count"] as? Int, 2)
        XCTAssertEqual(dumpABack["activeIndex"] as? Int, 0)

        // 切換到瀏覽器格：非對話格應標記 available = false
        store.setFocus(browserConv.id)
        let dumpBrowser = RightPanelModel.historyTimelineDump(store: store, workspace: workspace, searching: false)
        XCTAssertEqual(dumpBrowser["available"] as? Bool, false)
        XCTAssertEqual(dumpBrowser["mode"] as? String, "unavailable")
        XCTAssertEqual(dumpBrowser["count"] as? Int, 0)

        // 切換到終端機格：非對話格應標記 available = false
        store.setFocus(termConv.id)
        let dumpTerm = RightPanelModel.historyTimelineDump(store: store, workspace: workspace, searching: false)
        XCTAssertEqual(dumpTerm["available"] as? Bool, false)
        XCTAssertEqual(dumpTerm["mode"] as? String, "unavailable")
        XCTAssertEqual(dumpTerm["count"] as? Int, 0)

        // CodeLab 無 AI 模式：應標記為不可用
        store.setFocus(chatA.id)
        paneA.timeline.setNoAI(true)
        let dumpNoAI = RightPanelModel.historyTimelineDump(store: store, workspace: workspace, searching: false)
        XCTAssertEqual(dumpNoAI["available"] as? Bool, false)
        XCTAssertEqual(dumpNoAI["mode"] as? String, "unavailable")

        // 搜尋中：mode 應切換為 search
        paneA.timeline.setNoAI(false)
        let dumpSearching = RightPanelModel.historyTimelineDump(store: store, workspace: workspace, searching: true)
        XCTAssertEqual(dumpSearching["available"] as? Bool, true)
        XCTAssertEqual(dumpSearching["mode"] as? String, "search")
        XCTAssertEqual(dumpSearching["count"] as? Int, 2)
    }

    func testTimelineStateCachesSanitizedPreviewsForUnchangedTurns() {
        let state = ChatTimelineState()
        var sanitizedInputs: [(String, TimelineTurn.Role)] = []
        state.sanitizePreview = { raw, role in
            sanitizedInputs.append((raw, role))
            return TimelinePreview.sanitize(raw, role: role)
        }

        state.applySnapshot(
            rawItems: [
                ["id": "u-1", "role": "user", "preview": "第一問", "time": "早上 9:00"],
                ["id": "a-1", "role": "assistant", "preview": "第一答", "time": "早上 9:01"],
                ["id": "u-2", "role": "user", "preview": "第二問", "time": "早上 9:02"],
            ],
            hasMore: false,
            activeID: "u-2",
            change: .replace
        )
        XCTAssertEqual(sanitizedInputs.count, 3)

        // 既有三條未變、僅新增一條：不應對前 3 條重跑正規表示式
        state.applySnapshot(
            rawItems: [
                ["id": "u-1", "role": "user", "preview": "第一問", "time": "早上 9:00"],
                ["id": "a-1", "role": "assistant", "preview": "第一答", "time": "早上 9:01"],
                ["id": "u-2", "role": "user", "preview": "第二問", "time": "早上 9:02"],
                ["id": "a-2", "role": "assistant", "preview": "串流第一段", "time": ""],
            ],
            hasMore: false,
            activeID: "a-2",
            change: .append
        )
        XCTAssertEqual(sanitizedInputs.count, 4)
        XCTAssertEqual(sanitizedInputs.last?.0, "串流第一段")

        // 僅最後一條預覽更新：只重跑這一條
        state.applySnapshot(
            rawItems: [
                ["id": "u-1", "role": "user", "preview": "第一問", "time": "早上 9:00"],
                ["id": "a-1", "role": "assistant", "preview": "第一答", "time": "早上 9:01"],
                ["id": "u-2", "role": "user", "preview": "第二問", "time": "早上 9:02"],
                ["id": "a-2", "role": "assistant", "preview": "串流第一段加上更多文字", "time": "早上 9:03"],
            ],
            hasMore: false,
            activeID: "a-2",
            change: .update
        )
        XCTAssertEqual(sanitizedInputs.count, 5)
        XCTAssertEqual(state.items.last?.preview, "串流第一段加上更多文字")

        // 全部內容未變（僅 activeID 變動）：0 次重跑
        state.applySnapshot(
            rawItems: [
                ["id": "u-1", "role": "user", "preview": "第一問", "time": "早上 9:00"],
                ["id": "a-1", "role": "assistant", "preview": "第一答", "time": "早上 9:01"],
                ["id": "u-2", "role": "user", "preview": "第二問", "time": "早上 9:02"],
                ["id": "a-2", "role": "assistant", "preview": "串流第一段加上更多文字", "time": "早上 9:03"],
            ],
            hasMore: false,
            activeID: "u-1",
            change: .update
        )
        XCTAssertEqual(sanitizedInputs.count, 5)

        // reset 應清除快取
        state.reset()
        state.applySnapshot(
            rawItems: [
                ["id": "u-1", "role": "user", "preview": "第一問", "time": "早上 9:00"],
            ],
            hasMore: false,
            activeID: "u-1",
            change: .replace
        )
        XCTAssertEqual(sanitizedInputs.count, 6)
    }

    @MainActor
    func testNoAIToDialogueSwitchesRightPanelBackToTimelineAndSyncsReporting() throws {
        _ = NSApplication.shared
        let root = try makeTempDir("timeline-noai")
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        let projDir = root.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)

        let store = Store(directory: stateDir)
        let proj = Project(name: "proj", path: projDir.path)
        let chat = Conversation(projectID: proj.id, title: "程式課對話")
        store.projects = [proj]
        store.conversations = [chat]
        store.ensureLayout()
        store.show(chat.id)

        let workspace = Workspace(store: store, theme: makeTestTheme())
        guard let pane = workspace.pane(for: chat) as? ChatPane else {
            return XCTFail("應建立 ChatPane")
        }
        defer { workspace.close(chat.id) }

        var capturedJS: [String] = []
        pane.loadWebPageForTest = { _, _, _ in }
        pane.jsEvaluatorForTest = { capturedJS.append($0) }
        pane.bangLoadHandler = { _ in [] }
        pane.bangSaveHandler = { _, _ in }
        pane.persistOwnActivityHandler = { _, _ in }
        pane.ensureWeb()
        pane.handleWebReady(docId: "doc-noai")
        pane.handleScriptMessageBodyForTest([
            "type": "timeline",
            "docId": "doc-noai",
            "hasMore": false,
            "activeId": "t-2",
            "change": "replace",
            "items": [
                ["id": "t-1", "role": "user", "preview": "題目", "time": "早上 10:00"],
                ["id": "t-2", "role": "assistant", "preview": "解答", "time": "早上 10:01"],
            ],
        ])

        // 先切進「不用 AI」版面，再掛載右欄時鐘分頁（模擬在無 AI 模式打開時鐘分頁）
        pane.timeline.setNoAI(true)
        let panelModel = RightPanelModel.makeForTest(tab: .history, panelOn: true)
        let host = NSHostingView(
            rootView: RPHistoryTab(store: store, workspace: workspace, model: panelModel)
                .frame(width: 260, height: 360)
                .environment(\.uiScale, 1)
        )
        let win = NSWindow(
            contentRect: NSRect(x: -20000, y: -20000, width: 260, height: 360),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        win.contentView = host
        host.frame = NSRect(origin: .zero, size: NSSize(width: 260, height: 360))
        defer {
            win.contentView = nil
            win.close()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }

        func pump() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            host.layoutSubtreeIfNeeded()
        }

        func containsTimelineTrack(_ view: NSView) -> Bool {
            if view.accessibilityIdentifier() == "rightPanelTimelineTrack" { return true }
            return view.subviews.contains(where: containsTimelineTrack)
        }

        pump()
        XCTAssertFalse(containsTimelineTrack(host), "無 AI 模式應顯示提示，不顯示時間軸")
        XCTAssertFalse(pane.timelineReporting, "無 AI 模式不應啟用網頁端時間軸回報")

        // 只更新 timeline.setNoAI(false)（模擬 CodeLab.setMode → onModeChange），父層與視圖應自動換回時間軸
        capturedJS.removeAll()
        pane.timeline.setNoAI(false)
        pump()
        XCTAssertTrue(containsTimelineTrack(host), "從無 AI 切回對話後，右欄應自動換回時間軸")
        XCTAssertTrue(pane.timelineReporting, "切回對話後應啟用時間軸回報")
        XCTAssertTrue(capturedJS.contains("wb.setTimelineReporting(true)"), "應主動通知網頁端啟用並同步時間軸")

        // 收起右欄（F4）應停用回報；重新打開右欄應立即重新啟用同步
        capturedJS.removeAll()
        panelModel.setPanelOnForTest(false)
        pump()
        XCTAssertFalse(pane.timelineReporting)
        XCTAssertTrue(capturedJS.contains("wb.setTimelineReporting(false)"))

        capturedJS.removeAll()
        panelModel.setPanelOnForTest(true)
        pump()
        XCTAssertTrue(pane.timelineReporting)
        XCTAssertTrue(capturedJS.contains("wb.setTimelineReporting(true)"))
    }
}
