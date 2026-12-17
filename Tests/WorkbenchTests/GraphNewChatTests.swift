import AppKit
import Foundation
import XCTest
@testable import Workbench

final class GraphNewChatTests: XCTestCase {
    private struct Fixture {
        let dir: URL
        let store: Store
        let session: SessionLayout
        let root: ConvGroup
        let area: ConvGroup
        let chief: Conversation
        let rootChat: Conversation
        let areaChat: Conversation
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codenv-graph-new-chat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let store = Store(directory: dir)
        store.projects = []
        store.conversations = []
        store.sessions = []
        store.groups = []
        store.status = [:]

        let root = ConvGroup(name: "總指揮組")
        let area = ConvGroup(name: "施工班", parentID: root.id)
        store.groups = [root, area]

        let project = Project(name: "測試專案", path: dir.path, groupID: root.id)
        store.projects = [project]

        var chief = Conversation(projectID: project.id, title: "總指揮")
        chief.groupID = root.id

        var rootChat = Conversation(projectID: project.id, title: "根聊天室")
        rootChat.groupID = root.id

        var areaChat = Conversation(projectID: project.id, title: "區內聊天室")
        areaChat.groupID = area.id

        store.conversations = [chief, rootChat, areaChat]

        var session = SessionLayout(name: "測試總指揮", windows: [], groups: [root.id], chief: chief.id)
        session.commanderKind = "single"   // 明確指定 single：root 新增才允許（有子專案的 multi 型一定要指定區）
        store.sessions = [session]
        store.currentSession = session.id

        return Fixture(
            dir: dir,
            store: store,
            session: session,
            root: root,
            area: area,
            chief: chief,
            rootChat: rootChat,
            areaChat: areaChat
        )
    }

    private func makeGraphView(for fixture: Fixture) -> ChatGraphView {
        let view = ChatGraphView(frame: NSRect(x: 0, y: 0, width: 360, height: 320))
        view.store = fixture.store
        let infos: [GraphNodeInfo] = [
            GraphNodeInfo(
                id: fixture.chief.id, kind: .center, title: fixture.chief.title,
                parent: nil, state: .idle, context: nil, placed: true, hue: 0,
                rawTitle: fixture.chief.title
            ),
            GraphNodeInfo(
                id: fixture.area.id, kind: .area, title: fixture.area.name,
                parent: fixture.chief.id, state: .idle, context: nil, placed: true, hue: 0.2,
                rawTitle: fixture.area.name, areaGroupID: fixture.area.id
            ),
            GraphNodeInfo(
                id: fixture.rootChat.id, kind: .chat, title: fixture.rootChat.title,
                parent: fixture.chief.id, state: .idle, context: nil, placed: true, hue: 0,
                rawTitle: fixture.rootChat.title
            ),
            GraphNodeInfo(
                id: fixture.areaChat.id, kind: .chat, title: fixture.areaChat.title,
                parent: fixture.area.id, state: .idle, context: nil, placed: true, hue: 0.2,
                rawTitle: fixture.areaChat.title
            )
        ]
        let snap = GraphSnapshot(
            sessionID: fixture.session.id,
            name: fixture.session.name,
            nodes: infos,
            signature: 1,
            layout: .defaults
        )
        view.apply(snap)
        return view
    }

    private func triggerMenuItem(_ item: NSMenuItem?) {
        guard let item, let target = item.target, let action = item.action else {
            XCTFail("選單項目缺少 target 或 action")
            return
        }
        _ = target.perform(action)
    }

    // MARK: - 1. 選單項目測試

    func testBlankAreaContextMenuHasNewChatBeforeLayout() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        let view = makeGraphView(for: fixture)
        var capturedArea: UUID? = UUID()
        var triggered = false
        view.onPromptNewChat = { areaID in
            capturedArea = areaID
            triggered = true
        }

        let menu = try XCTUnwrap(view.contextMenuForTest(nodeID: nil))
        let titles = menu.items.map(\.title)
        let newIdx = try XCTUnwrap(titles.firstIndex(of: L("新增聊天室…")), "空白處選單應包含「新增聊天室…」")
        let layoutIdx = try XCTUnwrap(titles.firstIndex(of: L("版面…")), "空白處選單應包含「版面…」")
        XCTAssertLessThan(newIdx, layoutIdx, "「新增聊天室…」應排在「版面…」前面")

        triggerMenuItem(menu.items[newIdx])
        XCTAssertTrue(triggered)
        XCTAssertNil(capturedArea, "空白處新增應建在 root（areaGroupID == nil）")
    }

    func testChiefNodeContextMenuHasNewChatAndPreservesExistingItems() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let savedSelected = RightPanelModel.shared.selectedChat
        defer { RightPanelModel.shared.selectedChat = savedSelected }

        let view = makeGraphView(for: fixture)
        var capturedArea: UUID? = UUID()
        var triggered = false
        view.onPromptNewChat = { areaID in
            capturedArea = areaID
            triggered = true
        }

        let menu = try XCTUnwrap(view.contextMenuForTest(nodeID: fixture.chief.id))
        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles.contains(L("叫出來")))
        XCTAssertTrue(titles.contains(L("聊天室資訊…")))
        XCTAssertTrue(titles.contains(L("重新命名…")))
        XCTAssertTrue(titles.contains(L("新增聊天室…")))
        XCTAssertTrue(titles.contains(L("移到…")))
        XCTAssertTrue(titles.contains(L("封存")))
        XCTAssertTrue(titles.contains(L("MCP（下次啟動生效）")))

        triggerMenuItem(menu.items.first(where: { $0.title == L("新增聊天室…") }))
        XCTAssertTrue(triggered)
        XCTAssertNil(capturedArea, "總指揮節點新增應建在 root（areaGroupID == nil）")
    }

    func testAreaNodeContextMenuHasOnlyAddInAreaItem() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        let view = makeGraphView(for: fixture)
        var capturedArea: UUID?
        var triggered = false
        view.onPromptNewChat = { areaID in
            capturedArea = areaID
            triggered = true
        }

        let menu = try XCTUnwrap(view.contextMenuForTest(nodeID: fixture.area.id))
        let titles = menu.items.map(\.title)
        XCTAssertEqual(titles, [L("在這個區新增聊天室…")], "區節點選單應只有「在這個區新增聊天室…」一項")

        triggerMenuItem(menu.items.first)
        XCTAssertTrue(triggered)
        XCTAssertEqual(capturedArea, fixture.area.id, "區節點新增應帶入該區的 group id")
    }

    func testChatNodeContextMenuHasNewChatAndPreservesExistingItems() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let savedSelected = RightPanelModel.shared.selectedChat
        defer { RightPanelModel.shared.selectedChat = savedSelected }

        let view = makeGraphView(for: fixture)
        var capturedAreas: [UUID?] = []
        view.onPromptNewChat = { areaID in capturedAreas.append(areaID) }

        // 區內一般聊天室節點
        let areaChatMenu = try XCTUnwrap(view.contextMenuForTest(nodeID: fixture.areaChat.id))
        let areaTitles = areaChatMenu.items.map(\.title)
        XCTAssertTrue(areaTitles.contains(L("叫出來")))
        XCTAssertTrue(areaTitles.contains(L("聊天室資訊…")))
        XCTAssertTrue(areaTitles.contains(L("重新命名…")))
        XCTAssertTrue(areaTitles.contains(L("新增聊天室…")))
        XCTAssertTrue(areaTitles.contains(L("移到區…")))
        XCTAssertTrue(areaTitles.contains(L("移到…")))
        XCTAssertTrue(areaTitles.contains(L("封存")))
        XCTAssertTrue(areaTitles.contains(L("MCP（下次啟動生效）")))
        XCTAssertTrue(areaTitles.contains(L("讓總指揮改名")))

        triggerMenuItem(areaChatMenu.items.first(where: { $0.title == L("新增聊天室…") }))
        XCTAssertEqual(capturedAreas.last ?? nil, fixture.area.id, "區內聊天室右鍵新增應帶入所屬區 id")

        // root 一般聊天室節點
        let rootChatMenu = try XCTUnwrap(view.contextMenuForTest(nodeID: fixture.rootChat.id))
        XCTAssertTrue(rootChatMenu.items.map(\.title).contains(L("新增聊天室…")))
        triggerMenuItem(rootChatMenu.items.first(where: { $0.title == L("新增聊天室…") }))
        XCTAssertNil(capturedAreas.last ?? UUID(), "root 聊天室右鍵新增應建在 root（areaGroupID == nil）")
    }

    // MARK: - 2. 區歸屬與驗證測試

    func testCreateInRootPlacesChatOutsideAnyAreaAndSelectsIt() throws {
        let suite = temporaryTestSuiteName("graph-new-chat-root")
        defer { removeTestSuiteFile(suite) }
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let savedSelected = RightPanelModel.shared.selectedChat
        defer { RightPanelModel.shared.selectedChat = savedSelected }

        let result = GraphNewChat.create(
            in: fixture.store,
            name: "新根聊天室",
            engine: "claude",
            areaGroupID: nil,
            topic: "負責根層任務"
        )
        XCTAssertTrue(result.ok, "建立應成功，錯誤：\(result.error ?? "")")
        let created = try XCTUnwrap(result.conversation)
        XCTAssertEqual(created.title, "新根聊天室")
        XCTAssertEqual(created.model, "sonnet", "Claude 預設模型應維持 Sonnet")
        XCTAssertEqual(created.topic, "負責根層任務")
        XCTAssertEqual(fixture.store.groupOf(created), fixture.root.id)
        XCTAssertNil(fixture.store.areaID(of: created, in: fixture.store.allAreaNodes(fixture.session)),
                     "root 新增的聊天室不應落在任何區內")
        XCTAssertEqual(RightPanelModel.shared.selectedChat, created.id, "建好後應選中新聊天室")
        XCTAssertNil(fixture.store.locate(created.id), "建好後不應自動把新聊天室叫出來放進版面")
    }

    func testCreateInAreaPlacesChatInTargetArea() throws {
        let suite = temporaryTestSuiteName("graph-new-chat-area")
        defer { removeTestSuiteFile(suite) }
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let savedSelected = RightPanelModel.shared.selectedChat
        defer { RightPanelModel.shared.selectedChat = savedSelected }

        let result = GraphNewChat.create(
            in: fixture.store,
            name: "新施工聊天室",
            engine: "claude",
            areaGroupID: fixture.area.id,
            topic: "施工任務"
        )
        XCTAssertTrue(result.ok, "區內建立應成功，錯誤：\(result.error ?? "")")
        let created = try XCTUnwrap(result.conversation)
        XCTAssertEqual(fixture.store.groupOf(created), fixture.area.id, "區新增的聊天室 groupOf 應為該區")
        XCTAssertEqual(fixture.store.areaID(of: created, in: fixture.store.allAreaNodes(fixture.session)), fixture.area.id)
    }

    func testCreateFromAreaChatContextMenuPlacesChatInSameArea() throws {
        let suite = temporaryTestSuiteName("graph-new-chat-from-chat")
        defer { removeTestSuiteFile(suite) }
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let savedSelected = RightPanelModel.shared.selectedChat
        defer { RightPanelModel.shared.selectedChat = savedSelected }

        let view = makeGraphView(for: fixture)
        var createdResult: GraphNewChatResult?
        view.onPromptNewChat = { areaID in
            createdResult = GraphNewChat.create(
                in: fixture.store,
                name: "同區夥伴",
                engine: "claude",
                areaGroupID: areaID,
                topic: nil
            )
        }

        let menu = try XCTUnwrap(view.contextMenuForTest(nodeID: fixture.areaChat.id))
        triggerMenuItem(menu.items.first(where: { $0.title == L("新增聊天室…") }))

        let result = try XCTUnwrap(createdResult)
        XCTAssertTrue(result.ok, "從區內聊天室右鍵新增應成功，錯誤：\(result.error ?? "")")
        let created = try XCTUnwrap(result.conversation)
        XCTAssertEqual(fixture.store.groupOf(created), fixture.store.groupOf(fixture.areaChat),
                       "從區內某聊天室右鍵新增應落在同一區")
        XCTAssertEqual(fixture.store.groupOf(created), fixture.area.id)
    }

    func testValidationRejectsBlankNameOverlongTopicAndDuplicateName() throws {
        let suite = temporaryTestSuiteName("graph-new-chat-validation")
        defer { removeTestSuiteFile(suite) }
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        let initialCount = fixture.store.conversations.count

        // 名字空白被擋
        let blankResult = GraphNewChat.create(
            in: fixture.store,
            name: "   \n  ",
            engine: "claude",
            areaGroupID: nil,
            topic: nil,
            selectInPanel: false
        )
        XCTAssertFalse(blankResult.ok, "空白名字應被拒絕")
        XCTAssertNil(blankResult.conversation)
        XCTAssertNotNil(blankResult.error)
        XCTAssertEqual(fixture.store.conversations.count, initialCount)

        // topic 超長被擋
        let overlongTopic = String(repeating: "長", count: Store.topicLimit + 1)
        let topicResult = GraphNewChat.create(
            in: fixture.store,
            name: "合法名字",
            engine: "claude",
            areaGroupID: nil,
            topic: overlongTopic,
            selectInPanel: false
        )
        XCTAssertFalse(topicResult.ok, "超過 Store.topicLimit 的說明應被拒絕")
        XCTAssertNil(topicResult.conversation)
        XCTAssertNotNil(topicResult.error)
        XCTAssertEqual(fixture.store.conversations.count, initialCount)

        // 重名回錯誤
        let dupResult = GraphNewChat.create(
            in: fixture.store,
            name: fixture.areaChat.title,
            engine: "claude",
            areaGroupID: nil,
            topic: nil,
            selectInPanel: false
        )
        XCTAssertFalse(dupResult.ok, "同總指揮下重複名字應回錯誤")
        XCTAssertNil(dupResult.conversation)
        XCTAssertNotNil(dupResult.error)
        XCTAssertEqual(fixture.store.conversations.count, initialCount)
    }

    // MARK: - 位置選單（對話框）與 multi 型總指揮

    func testLocationOptionsOfferRootOnlyForSingleCommander() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let single = GraphNewChat.locationOptions(in: fixture.store)
        XCTAssertNil(single.first?.areaID, "single 型第一項是總指揮底下（不分區）")
        XCTAssertTrue(single.contains { $0.areaID == fixture.area.id }, "區也要列出來")

        var multi = fixture.session
        multi.commanderKind = "multi"
        if let i = fixture.store.sessions.firstIndex(where: { $0.id == multi.id }) { fixture.store.sessions[i] = multi }
        let options = GraphNewChat.locationOptions(in: fixture.store)
        XCTAssertFalse(options.contains { $0.areaID == nil }, "multi 型不提供 root 選項")
        XCTAssertTrue(options.contains { $0.areaID == fixture.area.id })
    }

    func testRootCreateInMultiCommanderReturnsReadableErrorAndCreatesNothing() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        var multi = fixture.session
        multi.commanderKind = "multi"
        if let i = fixture.store.sessions.firstIndex(where: { $0.id == multi.id }) { fixture.store.sessions[i] = multi }
        let before = fixture.store.conversations.count
        let result = GraphNewChat.create(in: fixture.store, name: "不該建成", engine: "claude", areaGroupID: nil, topic: nil)
        XCTAssertFalse(result.ok)
        XCTAssertTrue((result.error ?? "").contains("子專案"), "錯誤要說明 multi 型需要指定區：\(result.error ?? "")")
        XCTAssertEqual(fixture.store.conversations.count, before)
    }

    func testDefaultLocationIndexAndIndentForNestedAreas() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let child = ConvGroup(name: "子區", parentID: fixture.area.id)
        fixture.store.groups.append(child)
        let options = GraphNewChat.locationOptions(in: fixture.store)
        // single：root、施工班、子區（子區縮排一格）
        XCTAssertNil(options[0].areaID)
        let areaIdx = try XCTUnwrap(options.firstIndex { $0.areaID == fixture.area.id })
        let childIdx = try XCTUnwrap(options.firstIndex { $0.areaID == child.id })
        XCTAssertEqual(options[areaIdx].title, "施工班", "頂層區不縮排")
        XCTAssertEqual(options[childIdx].title, "　子區", "巢狀區縮排一個全形空白")
        XCTAssertEqual(GraphNewChat.defaultLocationIndex(options: options, areaGroupID: nil), 0)
        XCTAssertEqual(GraphNewChat.defaultLocationIndex(options: options, areaGroupID: child.id), childIdx)
        XCTAssertEqual(GraphNewChat.defaultLocationIndex(options: options, areaGroupID: UUID()), 0, "不在清單內退回第一項")
        // multi：沒有 root，nil 預設退回第一個區
        var multi = fixture.session
        multi.commanderKind = "multi"
        if let i = fixture.store.sessions.firstIndex(where: { $0.id == multi.id }) { fixture.store.sessions[i] = multi }
        let multiOptions = GraphNewChat.locationOptions(in: fixture.store)
        XCTAssertEqual(multiOptions.first?.areaID, fixture.area.id)
        XCTAssertEqual(GraphNewChat.defaultLocationIndex(options: multiOptions, areaGroupID: nil), 0)
    }
}
