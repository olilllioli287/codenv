import AppKit
import Foundation
import XCTest
@testable import Workbench

final class SoloChatModeTests: XCTestCase {
    private var savedEventLogSink: ((String, String) -> Void)?
    private var savedGoalsProvider: (() -> [CollabGoal])?
    private var savedTranscriptURLProvider: ((Conversation, Store) -> URL?)?
    private var loggedEvents: [(String, String)] = []
    private var tempDirs: [URL] = []

    override func setUp() {
        super.setUp()
        savedEventLogSink = EventLog.testSink
        savedGoalsProvider = GraphAssignmentTracker.shared.goalsProvider
        savedTranscriptURLProvider = GraphAssignmentTracker.shared.transcriptURLProvider
        loggedEvents = []
        EventLog.testSink = { [weak self] cat, msg in
            self?.loggedEvents.append((cat, msg))
        }
        GraphAssignmentTracker.shared.goalsProvider = { [] }
        GraphAssignmentTracker.shared.transcriptURLProvider = { _, _ in nil }
    }

    override func tearDown() {
        EventLog.testSink = savedEventLogSink
        GraphAssignmentTracker.shared.goalsProvider = savedGoalsProvider
        GraphAssignmentTracker.shared.transcriptURLProvider = savedTranscriptURLProvider
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs = []
        super.tearDown()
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

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codenv-solo-mode-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private struct Fixture {
        let dir: URL
        let store: Store
        let workspace: Workspace
        let rootA: ConvGroup
        let areaA1: ConvGroup
        let areaA2: ConvGroup
        let rootB: ConvGroup
        let projectA: Project
        let projectB: Project
        let chiefA: Conversation
        let workerClaudeA: Conversation
        let workerCodexA: Conversation
        let workerAreaA: Conversation
        let archivedA: Conversation
        let chiefB: Conversation
        let workerB: Conversation
        let sessionA: SessionLayout
        let sessionB: SessionLayout
    }

    private func makeFixture() throws -> Fixture {
        let dir = try makeTempDir()
        let store = Store(directory: dir)
        store.projects = []
        store.conversations = []
        store.sessions = []
        store.groups = []
        store.status = [:]

        let rootA = ConvGroup(name: "主組A")
        let areaA1 = ConvGroup(name: "前端區", parentID: rootA.id)
        let areaA2 = ConvGroup(name: "後端區", parentID: rootA.id)
        let rootB = ConvGroup(name: "別組B")
        store.groups = [rootA, areaA1, areaA2, rootB]

        let projectA = Project(name: "projA", path: dir.path, groupID: rootA.id)
        let projectB = Project(name: "projB", path: dir.path, groupID: rootB.id)
        store.projects = [projectA, projectB]

        let fixedCreatedAt = Date(timeIntervalSince1970: 1_764_900_000)
        var chiefA = Conversation(projectID: projectA.id, title: "總指揮A")
        chiefA.groupID = rootA.id
        chiefA.order = 1
        chiefA.createdAt = fixedCreatedAt

        var workerClaudeA = Conversation(projectID: projectA.id, title: "副把手A")
        workerClaudeA.groupID = rootA.id
        workerClaudeA.topic = "負責收尾"
        workerClaudeA.order = 2
        workerClaudeA.createdAt = fixedCreatedAt

        var workerCodexA = Conversation(projectID: projectA.id, title: "審查A")
        workerCodexA.groupID = areaA1.id
        workerCodexA.model = "codex:gpt-6.3-astra"
        workerCodexA.topic = "審查 diff"
        workerCodexA.order = 3
        workerCodexA.createdAt = fixedCreatedAt

        var workerAreaA = Conversation(projectID: projectA.id, title: "後端施工A")
        workerAreaA.groupID = areaA2.id
        workerAreaA.order = 4
        workerAreaA.createdAt = fixedCreatedAt

        var archivedA = Conversation(projectID: projectA.id, title: "已封存A")
        archivedA.groupID = rootA.id
        archivedA.manualArchive = true
        archivedA.order = 5
        archivedA.createdAt = fixedCreatedAt

        var chiefB = Conversation(projectID: projectB.id, title: "總指揮B")
        chiefB.groupID = rootB.id
        chiefB.order = 6
        chiefB.createdAt = fixedCreatedAt

        var workerB = Conversation(projectID: projectB.id, title: "成員B")
        workerB.groupID = rootB.id
        workerB.model = "codex:gpt-6.3-astra"
        workerB.order = 7
        workerB.createdAt = fixedCreatedAt

        store.conversations = [chiefA, workerClaudeA, workerCodexA, workerAreaA, archivedA, chiefB, workerB]

        let winA = WindowLayout(name: "1", root: .leaf(chiefA.id), focused: chiefA.id)
        let winB = WindowLayout(name: "1", root: .leaf(chiefB.id), focused: chiefB.id)
        let sessionA = SessionLayout(name: "指揮甲", windows: [winA], current: winA.id, groups: [rootA.id], chief: chiefA.id)
        let sessionB = SessionLayout(name: "指揮乙", windows: [winB], current: winB.id, groups: [rootB.id], chief: chiefB.id)
        store.sessions = [sessionA, sessionB]
        store.currentSession = sessionA.id
        XCTAssertTrue(store.saveNow())

        let workspace = Workspace(store: store, theme: makeTestTheme())
        return Fixture(
            dir: dir,
            store: store,
            workspace: workspace,
            rootA: rootA,
            areaA1: areaA1,
            areaA2: areaA2,
            rootB: rootB,
            projectA: projectA,
            projectB: projectB,
            chiefA: chiefA,
            workerClaudeA: workerClaudeA,
            workerCodexA: workerCodexA,
            workerAreaA: workerAreaA,
            archivedA: archivedA,
            chiefB: chiefB,
            workerB: workerB,
            sessionA: sessionA,
            sessionB: sessionB
        )
    }

    // MARK: - 1. 舊 state.json 相容與持久化

    func testLegacySessionLayoutDecodesWithoutSoloModeAndOmitsKeyWhenOff() throws {
        let legacyJSON = """
        {
          "id": "11111111-1111-4111-8111-111111111111",
          "name": "舊版總指揮",
          "windows": [],
          "groups": []
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(SessionLayout.self, from: legacyJSON)
        XCTAssertNil(decoded.soloMode)
        XCTAssertFalse(decoded.isSoloMode)

        let reencoded = try JSONEncoder().encode(decoded)
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        XCTAssertFalse(dict.keys.contains("soloMode"), "預設關閉時不得寫出 soloMode 鍵")
    }

    private func normalizedForSnapshot(_ convs: [Conversation]) -> [Conversation] {
        // Store.init 同步選取焦點會更新 chief 的 lastOpened；其餘全部欄位必須逐一相同
        convs.map { c in
            var copy = c
            copy.lastOpened = .distantPast
            return copy
        }
    }

    func testSoloModePersistsAcrossReloadAndRestoresDataIdenticallyWhenDisabled() throws {
        let fx = try makeFixture()
        let beforeConvs = normalizedForSnapshot(fx.store.conversations)
        let beforeGroups = fx.store.groups
        let beforeNote = try XCTUnwrap(fx.store.commanderRoleNote(for: fx.chiefA.id, sidebarModeOverride: "commander"))

        let t1 = Date(timeIntervalSince1970: 1_765_000_000)
        let onRes = fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: true, now: t1)
        XCTAssertEqual(onRes, .changed(enabled: true, chiefID: fx.chiefA.id))

        // 重開 Store：開關狀態保留，且聊天室、區、名稱、封存全部未動
        let reloadedOn = Store(directory: fx.dir)
        let reloadedSessionA = try XCTUnwrap(reloadedOn.sessions.first { $0.id == fx.sessionA.id })
        let reloadedSessionB = try XCTUnwrap(reloadedOn.sessions.first { $0.id == fx.sessionB.id })
        XCTAssertTrue(reloadedSessionA.isSoloMode)
        XCTAssertFalse(reloadedSessionB.isSoloMode)
        XCTAssertEqual(normalizedForSnapshot(reloadedOn.conversations), beforeConvs, "開啟單聊天室模式不得封存、刪除或修改任何聊天室")
        XCTAssertEqual(reloadedOn.groups, beforeGroups, "開啟單聊天室模式不得修改任何區")

        // 確認 state.json 確實寫入 soloMode: true
        let rawOn = try JSONSerialization.jsonObject(with: Data(contentsOf: fx.dir.appendingPathComponent("state.json"))) as? [String: Any]
        let rawSessionsOn = rawOn?["sessions"] as? [[String: Any]] ?? []
        let rawAOn = rawSessionsOn.first { ($0["id"] as? String) == fx.sessionA.id.uuidString }
        XCTAssertEqual(rawAOn?["soloMode"] as? Bool, true)

        // 關閉後：重開 Store，狀態回到關閉，且全部資料與系統提示完全一致
        let t2 = Date(timeIntervalSince1970: 1_765_003_600)
        let offRes = reloadedOn.setCommanderSoloMode(fx.sessionA.id, enabled: false, now: t2)
        XCTAssertEqual(offRes, .changed(enabled: false, chiefID: fx.chiefA.id))

        let reloadedOff = Store(directory: fx.dir)
        XCTAssertFalse(try XCTUnwrap(reloadedOff.sessions.first { $0.id == fx.sessionA.id }).isSoloMode)
        XCTAssertEqual(normalizedForSnapshot(reloadedOff.conversations), beforeConvs)
        XCTAssertEqual(reloadedOff.groups, beforeGroups)
        let afterNote = try XCTUnwrap(reloadedOff.commanderRoleNote(for: fx.chiefA.id, sidebarModeOverride: "commander"))
        XCTAssertEqual(afterNote, beforeNote, "關閉後系統提示應完全回到原版")

        let rawOff = try JSONSerialization.jsonObject(with: Data(contentsOf: fx.dir.appendingPathComponent("state.json"))) as? [String: Any]
        let rawSessionsOff = rawOff?["sessions"] as? [[String: Any]] ?? []
        let rawAOff = rawSessionsOff.first { ($0["id"] as? String) == fx.sessionA.id.uuidString }
        XCTAssertFalse(rawAOff?.keys.contains("soloMode") ?? true, "關閉後應省略 soloMode 鍵")

        // 開與關各記一筆時間在狀態資料夾
        let logs = reloadedOff.readSoloModeLog()
        XCTAssertEqual(logs.count, 2)
        XCTAssertEqual(logs[0].action, "enabled")
        XCTAssertTrue(logs[0].enabled)
        XCTAssertEqual(logs[0].sessionID, fx.sessionA.id.uuidString.lowercased())
        XCTAssertEqual(logs[0].commander, "指揮甲")
        XCTAssertEqual(logs[1].action, "disabled")
        XCTAssertFalse(logs[1].enabled)
        XCTAssertNotEqual(logs[0].timestamp, logs[1].timestamp)
    }

    // MARK: - 2. 底下有聊天室正在工作時不讓開啟並提示是哪幾格

    func testBlocksEnableWhenSubordinateChatsAreBusy() throws {
        let fx = try makeFixture()
        fx.store.status[fx.workerClaudeA.id] = .working
        fx.store.status[fx.workerCodexA.id] = .waiting
        // 總指揮自己正在工作不應算入「底下其他聊天室」（或額外由閒置重啟處理）；封存聊天室也不應誤報
        fx.store.status[fx.archivedA.id] = .working

        let res = fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: true)
        guard case .blocked(let busyTitles) = res else {
            return XCTFail("預期被阻擋，實際：\(res)")
        }
        XCTAssertEqual(Set(busyTitles), Set(["副把手A", "審查A"]))
        XCTAssertFalse(fx.store.sessions.first { $0.id == fx.sessionA.id }?.isSoloMode ?? true)
        XCTAssertTrue(fx.store.readSoloModeLog().isEmpty, "開啟被擋不應寫入紀錄檔")

        // 改以 extraBusy 檢查（例如未送達輸入或背景任務）
        fx.store.status[fx.workerClaudeA.id] = nil
        fx.store.status[fx.workerCodexA.id] = nil
        let extraRes = fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: true, extraBusy: { $0 == fx.workerAreaA.id })
        XCTAssertEqual(extraRes, .blocked(busyTitles: ["後端施工A"]))

        // 全部閒置後可正常開啟
        let okRes = fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: true)
        XCTAssertEqual(okRes, .changed(enabled: true, chiefID: fx.chiefA.id))
        XCTAssertEqual(fx.store.readSoloModeLog().count, 1)
    }

    // MARK: - 3. 短版角色說明與啟動系統提示

    func testCommanderRoleNoteSwitchesBetweenShortAndFull() throws {
        let fx = try makeFixture()
        let full = try XCTUnwrap(fx.store.commanderRoleNote(for: fx.chiefA.id, sidebarModeOverride: "commander"))
        XCTAssertTrue(full.contains("副把手A"))
        XCTAssertTrue(full.contains("你底下的聊天室"))

        XCTAssertEqual(fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: true), .changed(enabled: true, chiefID: fx.chiefA.id))
        let short = try XCTUnwrap(fx.store.commanderRoleNote(for: fx.chiefA.id, sidebarModeOverride: "commander"))
        XCTAssertLessThan(short.count, full.count)
        XCTAssertTrue(short.contains("單聊天室模式"))
        XCTAssertTrue(short.contains("自己做"))
        XCTAssertTrue(short.contains("子代理"))
        XCTAssertTrue(short.contains("codex exec"))
        XCTAssertTrue(short.contains("agyp"))
        XCTAssertTrue(short.contains("副把手"))
        XCTAssertTrue(short.contains("commit／出版"))
        XCTAssertFalse(short.contains("副把手A"), "短版不應列出底下其他聊天室名單")

        // 確認 ChatSession 啟動組裝的 --append-system-prompt 會帶入短版角色說明
        let prompt = ChatSession.appendSystemPromptText(
            shownName: fx.chiefA.title,
            topic: nil,
            role: short,
            protectsSharedMemory: false,
            unattendedNote: "test-unattended"
        )
        XCTAssertTrue(prompt.contains(short))

        // 其他總指揮不受影響
        let otherNote = try XCTUnwrap(fx.store.commanderRoleNote(for: fx.chiefB.id, sidebarModeOverride: "commander"))
        XCTAssertTrue(otherNote.contains("成員B"))
        XCTAssertFalse(otherNote.contains("單聊天室模式"))

        // 關閉後回原版
        XCTAssertEqual(fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: false), .changed(enabled: false, chiefID: fx.chiefA.id))
        XCTAssertEqual(fx.store.commanderRoleNote(for: fx.chiefA.id, sidebarModeOverride: "commander"), full)
    }

    // MARK: - 4. codenv-todo new／new_engine／send／wake 閘門（含 BrowserServer 路由）

    func testSoloModeBlocksTeamCommandsAndPreservesSelfAndOtherCommanders() throws {
        let fx = try makeFixture()
        XCTAssertEqual(fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: true), .changed(enabled: true, chiefID: fx.chiefA.id))

        let server = BrowserServer()
        server.soloModeGate = { cmd, caller, target, wakeCmd in
            fx.store.soloModeCommandError(cmd: cmd, caller: caller, target: target, wakeCommander: wakeCmd)
        }
        var invoked: [String] = []
        server.newChat = { _, name, _, _, _, _, _, _, _, _, _, done in
            invoked.append("new:\(name)")
            done(["ok": true])
        }
        server.newEngineChat = { _, name, engine, _, _, _, _, _, _, _, done in
            invoked.append("new_engine:\(engine):\(name)")
            done(["ok": true])
        }
        server.sendChat = { _, target, _, _, _, _, _, _, _, done in
            invoked.append("send:\(target)")
            done(["ok": true])
        }
        server.wake = { name, _, done in
            invoked.append("wake:\(name)")
            done(["ok": true])
        }
        server.wakeCommander = { _, done in
            invoked.append("wake_commander")
            done(["ok": true])
        }

        func call(_ req: [String: Any]) -> [String: Any] {
            var out: [String: Any] = [:]
            server.handleRequestForTest(req) { out = $0 }
            return out
        }

        let chiefAID = fx.chiefA.id.uuidString.lowercased()
        let workerAID = fx.workerClaudeA.id.uuidString.lowercased()
        let chiefBID = fx.chiefB.id.uuidString.lowercased()

        // Team A 內發出的 new / new_engine / send(成員) / wake(成員) 全部回「單聊天室模式中」
        let rNew = call(["cmd": "new", "conv": chiefAID, "name": "新分支"])
        XCTAssertEqual(rNew["ok"] as? Bool, false)
        XCTAssertEqual(rNew["error"] as? String, "單聊天室模式中")

        let rNewEngine = call(["cmd": "new_engine", "conv": chiefAID, "name": "新codex", "engine": "codex"])
        XCTAssertEqual(rNewEngine["ok"] as? Bool, false)
        XCTAssertEqual(rNewEngine["error"] as? String, "單聊天室模式中")

        let rSendClaude = call(["cmd": "send", "conv": chiefAID, "target": "副把手A", "text": "hello"])
        XCTAssertEqual(rSendClaude["ok"] as? Bool, false)
        XCTAssertEqual(rSendClaude["error"] as? String, "單聊天室模式中")

        let rSendCodex = call(["cmd": "send", "conv": chiefAID, "target": "審查A", "text": "review"])
        XCTAssertEqual(rSendCodex["ok"] as? Bool, false)
        XCTAssertEqual(rSendCodex["error"] as? String, "單聊天室模式中")

        let rSendByPrefix = call(["cmd": "send", "conv": chiefAID, "target": String(fx.workerCodexA.id.uuidString.prefix(8)), "text": "review"])
        XCTAssertEqual(rSendByPrefix["ok"] as? Bool, false)
        XCTAssertEqual(rSendByPrefix["error"] as? String, "單聊天室模式中")

        let rWakeMember = call(["cmd": "wake", "conv": chiefAID, "name": "副把手A"])
        XCTAssertEqual(rWakeMember["ok"] as? Bool, false)
        XCTAssertEqual(rWakeMember["error"] as? String, "單聊天室模式中")

        let rWakeCommanderFromWorker = call(["cmd": "wake", "conv": workerAID, "commander": true])
        XCTAssertEqual(rWakeCommanderFromWorker["ok"] as? Bool, false)
        XCTAssertEqual(rWakeCommanderFromWorker["error"] as? String, "單聊天室模式中")

        XCTAssertTrue(invoked.isEmpty, "被單聊天室模式擋下的指令不得呼叫後端")

        // Store 層直接呼叫也同樣阻擋
        let directNew = fx.store.commanderCreate(caller: chiefAID, name: "直建", dir: nil)
        XCTAssertEqual(directNew.reply["ok"] as? Bool, false)
        XCTAssertEqual(directNew.reply["error"] as? String, "單聊天室模式中")
        XCTAssertNil(directNew.conversation)

        let directEngine = fx.store.commanderCreateEngine(caller: chiefAID, name: "直建codex", engine: "codex", dir: nil, project: nil, model: nil, effort: nil, mcp: nil, topic: nil)
        XCTAssertEqual(directEngine.reply["ok"] as? Bool, false)
        XCTAssertEqual(directEngine.reply["error"] as? String, "單聊天室模式中")
        XCTAssertNil(directEngine.conversation)

        // 對自己：行為不變（含 self、標題、id 前綴，以及對自己的 mcp 設定不受阻擋）
        XCTAssertEqual(call(["cmd": "send", "conv": chiefAID, "target": "self", "text": "note"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "send", "conv": chiefAID, "target": "總指揮A", "text": "note"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "send", "conv": chiefAID, "target": String(fx.chiefA.id.uuidString.prefix(8)), "text": "note"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "wake", "conv": chiefAID, "name": "總指揮A"])["ok"] as? Bool, true)
        let selfMcp = fx.store.commanderSetMcp(caller: chiefAID, target: "self", mode: "lite")
        XCTAssertEqual(selfMcp["ok"] as? Bool, true)

        // 區內成員不分大小寫回報 Claude 區長也會被單聊天室模式擋下
        if let areaIdx = fx.store.groups.firstIndex(where: { $0.id == fx.areaA2.id }) {
            fx.store.groups[areaIdx].areaLeadID = fx.workerAreaA.id
        }
        var leadChild = Conversation(projectID: fx.projectA.id, title: "後端子格")
        leadChild.groupID = fx.areaA2.id
        fx.store.conversations.append(leadChild)
        let rReportLead = call(["cmd": "send", "conv": leadChild.id.uuidString.lowercased(), "target": "後端施工a", "text": "done"])
        XCTAssertEqual(rReportLead["ok"] as? Bool, false)
        XCTAssertEqual(rReportLead["error"] as? String, "單聊天室模式中")

        // 對其他總指揮：行為不變
        XCTAssertEqual(call(["cmd": "wake", "conv": chiefAID, "name": "總指揮B"])["ok"] as? Bool, true)

        // 其他總指揮（Team B）自己的 new／new_engine／send／wake 與喚醒總指揮A 全部不受影響
        XCTAssertEqual(call(["cmd": "new", "conv": chiefBID, "name": "B分支"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "new_engine", "conv": chiefBID, "name": "Bcodex", "engine": "codex"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "send", "conv": chiefBID, "target": "成員B", "text": "go"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "wake", "conv": chiefBID, "name": "成員B"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "wake", "conv": chiefBID, "name": "總指揮A"])["ok"] as? Bool, true)

        // 關閉單聊天室模式後，Team A 全部指令恢復放行
        XCTAssertEqual(fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: false), .changed(enabled: false, chiefID: fx.chiefA.id))
        XCTAssertEqual(call(["cmd": "new", "conv": chiefAID, "name": "恢復後分支"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "send", "conv": chiefAID, "target": "審查A", "text": "resume"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "wake", "conv": chiefAID, "name": "副把手A"])["ok"] as? Bool, true)
    }

    // MARK: - 5. 側欄／右欄聊天室清單與關聯圖收起與還原

    func testRightPanelAndGraphCollapseToChiefOnlyAndRestoreCleanly() throws {
        let fx = try makeFixture()

        let beforeChats = RPData.chats(fx.store, workspace: fx.workspace)
        XCTAssertFalse(beforeChats.isSoloMode)
        XCTAssertEqual(beforeChats.count, 4) // chiefA + workerClaudeA + workerCodexA + workerAreaA
        XCTAssertEqual(beforeChats.archived.count, 1)
        let beforeSectionNames = beforeChats.sections.compactMap(\.name)
        XCTAssertTrue(beforeSectionNames.contains("前端區"))
        XCTAssertTrue(beforeSectionNames.contains("後端區"))
        let beforeGraph = try XCTUnwrap(RPData.graph(fx.store, workspace: fx.workspace))
        XCTAssertGreaterThan(beforeGraph.nodes.count, 1)

        // 開啟單聊天室模式
        XCTAssertEqual(fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: true), .changed(enabled: true, chiefID: fx.chiefA.id))
        let soloChats = RPData.chats(fx.store, workspace: fx.workspace)
        XCTAssertTrue(soloChats.isSoloMode)
        XCTAssertEqual(soloChats.soloHiddenCount, 3)
        XCTAssertEqual(soloChats.sections.count, 1)
        XCTAssertEqual(soloChats.sections[0].rows.map(\.id), [fx.chiefA.id])
        XCTAssertTrue(soloChats.archived.isEmpty)
        XCTAssertEqual(soloChats.count, 1)

        let soloSummary = RPData.chatHeaderSummary(fx.store)
        XCTAssertTrue(soloSummary.isSoloMode)
        XCTAssertEqual(soloSummary.count, 1)
        XCTAssertEqual(soloSummary.soloHiddenCount, 3)

        let soloGraphIDs = RPData.graphConversationNodeIDs(fx.store)
        XCTAssertEqual(soloGraphIDs, [fx.chiefA.id])
        let soloGraph = try XCTUnwrap(RPData.graph(fx.store, workspace: fx.workspace))
        XCTAssertEqual(soloGraph.nodes.count, 1)
        XCTAssertEqual(soloGraph.nodes[0].id, fx.chiefA.id)

        // 關聯圖空白處與中心節點右鍵在單聊天室模式下都不露出「新增聊天室…」
        let graphView = ChatGraphView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        graphView.store = fx.store
        graphView.apply(soloGraph)
        let soloBlankTitles = graphView.contextMenuForTest(nodeID: nil)?.items.map(\.title) ?? []
        XCTAssertFalse(soloBlankTitles.contains(L("新增聊天室…")))
        XCTAssertTrue(soloBlankTitles.contains(L("版面…")))
        let soloCenterTitles = graphView.contextMenuForTest(nodeID: fx.chiefA.id)?.items.map(\.title) ?? []
        XCTAssertFalse(soloCenterTitles.contains(L("新增聊天室…")), "單聊天室模式下右鍵中心節點不應露出新增聊天室")
        XCTAssertTrue(soloCenterTitles.contains(L("叫出來")))

        // 切到別的總指揮（Team B）不受影響
        fx.store.currentSession = fx.sessionB.id
        let bChats = RPData.chats(fx.store, workspace: fx.workspace)
        XCTAssertFalse(bChats.isSoloMode)
        XCTAssertEqual(bChats.count, 2)

        // 切回 Team A 並關閉單聊天室模式：聊天室、區、封存與關聯圖選單全部回到開啟前的原樣
        fx.store.currentSession = fx.sessionA.id
        XCTAssertEqual(fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: false), .changed(enabled: false, chiefID: fx.chiefA.id))
        let restoredGraph = try XCTUnwrap(RPData.graph(fx.store, workspace: fx.workspace))
        graphView.apply(restoredGraph)
        let restoredCenterTitles = graphView.contextMenuForTest(nodeID: fx.chiefA.id)?.items.map(\.title) ?? []
        XCTAssertTrue(restoredCenterTitles.contains(L("新增聊天室…")), "關閉單聊天室模式後右鍵中心節點應恢復新增聊天室")
        let restoredChats = RPData.chats(fx.store, workspace: fx.workspace)
        XCTAssertFalse(restoredChats.isSoloMode)
        XCTAssertEqual(restoredChats.count, beforeChats.count)
        XCTAssertEqual(restoredChats.sections.map(\.name), beforeChats.sections.map(\.name))
        XCTAssertEqual(restoredChats.sections.map { $0.rows.map(\.id) }, beforeChats.sections.map { $0.rows.map(\.id) })
        XCTAssertEqual(restoredChats.archived.map(\.id), beforeChats.archived.map(\.id))
    }

    // MARK: - 6. 切換時閒置總指揮重開機制

    func testIdleCommanderSessionRestartsOnToggleAndSkipsWhenNotRunningOrBusy() throws {
        let dir = try makeTempDir()
        let session = ChatSession(claudeSession: UUID(), directory: dir.path)
        var terminatedCount = 0
        session.onTerminated = { terminatedCount += 1 }

        // 未啟動時不重開
        session.isRunningForTest = false
        XCTAssertFalse(session.restartForSettingChangeIfIdle())
        XCTAssertEqual(terminatedCount, 0)

        // 運行中且閒置：以 settingRestart 結束，下一則訊息前重開（不丟 claudeSession）
        let originalClaudeSession = session.claudeSession
        session.isRunningForTest = true
        XCTAssertTrue(session.restartForSettingChangeIfIdle())
        XCTAssertEqual(terminatedCount, 1)
        XCTAssertEqual(session.claudeSession, originalClaudeSession)

        // 運行中且有未回送輸入（忙碌中）：不強制中斷
        session.isRunningForTest = true
        session.outgoingWriteForTest = { _ in true }
        XCTAssertTrue(session.send(text: "ping", images: [], uuid: UUID().uuidString))
        XCTAssertEqual(session.status, .working)
        XCTAssertFalse(session.restartForSettingChangeIfIdle())
        XCTAssertEqual(terminatedCount, 1)
    }

    // MARK: - 7. 右鍵選單規格與 i18n

    func testCommanderMenuSpecAndEnJsonIncludeSoloModeKeys() throws {
        let commanderItems = CommanderRowMenuSpec.topLevelTitles(isCommander: true)
        guard let kindIdx = commanderItems.firstIndex(of: L("總指揮類型")),
              let soloIdx = commanderItems.firstIndex(of: L("單聊天室模式（實驗）")) else {
            return XCTFail("總指揮右鍵選單缺少「總指揮類型」或「單聊天室模式（實驗）」")
        }
        XCTAssertEqual(soloIdx, kindIdx + 1, "單聊天室模式開關應緊鄰總指揮類型同一區")
        XCTAssertFalse(CommanderRowMenuSpec.topLevelTitles(isCommander: false).contains(L("單聊天室模式（實驗）")))

        let enURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/i18n/en.json")
        let data = try Data(contentsOf: enURL)
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        let requiredKeys = [
            "單聊天室模式（實驗）",
            "單聊",
            "已收起 %@ 個聊天室（實驗中）",
            "單聊天室模式（實驗中）：已收起 %@ 個聊天室",
            "目前無法開啟單聊天室模式",
            "底下還有聊天室正在工作中，請等它們結束後再開啟：\n%@",
        ]
        for key in requiredKeys {
            XCTAssertNotNil(dict[key], "en.json 缺少翻譯鍵：\(key)")
        }
    }

    // MARK: - 8. 回歸修復驗證：touch／handoff／dispatch_resume／忙碌切換補重啟

    func testSoloModeBlocksSameTeamTouchAndAllowsOtherCommanders() throws {
        let fx = try makeFixture()
        if let areaIdx = fx.store.groups.firstIndex(where: { $0.id == fx.areaA2.id }) {
            fx.store.groups[areaIdx].areaLeadID = fx.workerAreaA.id
        }
        XCTAssertEqual(fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: true), .changed(enabled: true, chiefID: fx.chiefA.id))

        let server = BrowserServer()
        server.soloModeGate = { cmd, caller, target, wakeCmd in
            fx.store.soloModeCommandError(cmd: cmd, caller: caller, target: target, wakeCommander: wakeCmd)
        }
        var invoked: [String] = []
        server.touch = { name, _, done in
            invoked.append("touch:\(name)")
            done(["ok": true, "name": name])
        }

        func call(_ req: [String: Any]) -> [String: Any] {
            var out: [String: Any] = [:]
            server.handleRequestForTest(req) { out = $0 }
            return out
        }

        let chiefAID = fx.chiefA.id.uuidString.lowercased()
        let workerAID = fx.workerClaudeA.id.uuidString.lowercased()
        let areaLeadAID = fx.workerAreaA.id.uuidString.lowercased()
        let chiefBID = fx.chiefB.id.uuidString.lowercased()

        // Team A（solo 中）同隊呼叫者 touch 同隊其他成員一律擋下
        let rChiefToWorker = call(["cmd": "touch", "conv": chiefAID, "name": "副把手A"])
        XCTAssertEqual(rChiefToWorker["ok"] as? Bool, false)
        XCTAssertEqual(rChiefToWorker["error"] as? String, "單聊天室模式中")

        let rWorkerToChief = call(["cmd": "touch", "conv": workerAID, "name": "總指揮A"])
        XCTAssertEqual(rWorkerToChief["ok"] as? Bool, false)
        XCTAssertEqual(rWorkerToChief["error"] as? String, "單聊天室模式中")

        let rLeadToChief = call(["cmd": "touch", "conv": areaLeadAID, "name": "總指揮A"])
        XCTAssertEqual(rLeadToChief["ok"] as? Bool, false)
        XCTAssertEqual(rLeadToChief["error"] as? String, "單聊天室模式中")
        XCTAssertTrue(invoked.isEmpty, "被單聊天室模式擋下的 touch 不得進入後端")

        // 對自己與對其他總指揮照舊；其他總指揮的 touch 照舊
        XCTAssertEqual(call(["cmd": "touch", "conv": chiefAID, "name": "總指揮A"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "touch", "conv": chiefAID, "name": "總指揮B"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "touch", "conv": chiefBID, "name": "成員B"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "touch", "conv": chiefBID, "name": "總指揮A"])["ok"] as? Bool, true)

        // 直接呼叫 Store.executeTouch 也必須過 solo 閘門，不得喚醒收起成員
        var startCalls = 0
        let runtime = TouchRuntime(
            isPlaced: { _ in false },
            markWoken: { _ in },
            unmarkWoken: { _ in },
            resetIdleTimer: { _ in },
            isRunning: { _ in false },
            currentPID: { _ in 7777 },
            registration: { TouchRegistration(pid: 7777, name: $0.title) },
            tryStart: { _ in
                startCalls += 1
                return .started
            },
            scheduleAfter: { _, block in block() },
            now: { Date() }
        )
        var directBlocked: [String: Any] = [:]
        fx.store.executeTouch(name: "副把手A", caller: chiefAID, runtime: runtime) { directBlocked = $0 }
        XCTAssertEqual(directBlocked["ok"] as? Bool, false)
        XCTAssertEqual(directBlocked["error"] as? String, "單聊天室模式中")
        XCTAssertEqual(startCalls, 0, "executeTouch 擋下後不得啟動成員程序")

        // 其他總指揮直接 executeTouch 總指揮A 照舊放行
        var directOther: [String: Any] = [:]
        fx.store.executeTouch(name: "總指揮A", caller: chiefBID, runtime: runtime) { directOther = $0 }
        XCTAssertEqual(directOther["ok"] as? Bool, true)
        XCTAssertEqual(startCalls, 1)

        // 關閉單聊天室模式後恢復放行
        XCTAssertEqual(fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: false), .changed(enabled: false, chiefID: fx.chiefA.id))
        var directRestored: [String: Any] = [:]
        fx.store.executeTouch(name: "副把手A", caller: chiefAID, runtime: runtime) { directRestored = $0 }
        XCTAssertEqual(directRestored["ok"] as? Bool, true)
        XCTAssertEqual(startCalls, 2)
    }

    func testSoloModeBlocksHandoffCreateSendAndFinishForSameTeam() throws {
        let fx = try makeFixture()
        XCTAssertEqual(fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: true), .changed(enabled: true, chiefID: fx.chiefA.id))

        let server = BrowserServer()
        server.soloModeGate = { cmd, caller, target, wakeCmd in
            fx.store.soloModeCommandError(cmd: cmd, caller: caller, target: target, wakeCommander: wakeCmd)
        }
        var invoked: [String] = []
        server.handoffCreate = { _, target, name, _, done in
            invoked.append("handoff_create:\(target)->\(name)")
            done(["ok": true])
        }
        server.handoffSend = { _, target, _, done in
            invoked.append("handoff_send:\(target)")
            done(["ok": true])
        }
        server.handoffFinish = { _, oldID, newID, done in
            invoked.append("handoff_finish:\(oldID)->\(newID)")
            done(["ok": true])
        }

        func call(_ req: [String: Any]) -> [String: Any] {
            var out: [String: Any] = [:]
            server.handleRequestForTest(req) { out = $0 }
            return out
        }

        let chiefAID = fx.chiefA.id.uuidString.lowercased()
        let chiefBID = fx.chiefB.id.uuidString.lowercased()
        let oldAID = fx.workerClaudeA.id.uuidString.lowercased()
        let newAID = fx.workerAreaA.id.uuidString.lowercased()

        // BrowserServer 路由：solo 模式下同隊 handoff_create／handoff_send／handoff_finish 一律拒絕
        let rCreate = call(["cmd": "handoff_create", "conv": chiefAID, "target": "副把手A", "name": "副把手A（交接中）", "model": "sonnet"])
        XCTAssertEqual(rCreate["ok"] as? Bool, false)
        XCTAssertEqual(rCreate["error"] as? String, "單聊天室模式中")

        let rSend = call(["cmd": "handoff_send", "conv": chiefAID, "target": "副把手A", "text": "交接摘要"])
        XCTAssertEqual(rSend["ok"] as? Bool, false)
        XCTAssertEqual(rSend["error"] as? String, "單聊天室模式中")

        let rFinish = call(["cmd": "handoff_finish", "conv": chiefAID, "oldID": oldAID, "newID": newAID])
        XCTAssertEqual(rFinish["ok"] as? Bool, false)
        XCTAssertEqual(rFinish["error"] as? String, "單聊天室模式中")
        XCTAssertTrue(invoked.isEmpty, "被單聊天室模式擋下的 handoff 指令不得呼叫後端")

        // Store 層直接呼叫同樣擋下，不得開新聊天室或封存舊成員
        let countBefore = fx.store.conversations.count
        let directCreate = fx.store.commanderHandoffCreate(caller: chiefAID, target: "副把手A", name: "副把手A（交接中）", model: "sonnet")
        XCTAssertEqual(directCreate.reply["ok"] as? Bool, false)
        XCTAssertEqual(directCreate.reply["error"] as? String, "單聊天室模式中")
        XCTAssertNil(directCreate.conversation)
        XCTAssertEqual(fx.store.conversations.count, countBefore)

        let directFinish = fx.store.commanderFinishHandoff(caller: chiefAID, oldID: oldAID, newID: newAID)
        XCTAssertEqual(directFinish["ok"] as? Bool, false)
        XCTAssertEqual(directFinish["error"] as? String, "單聊天室模式中")
        XCTAssertFalse(fx.store.isArchived(try XCTUnwrap(fx.store.conversation(fx.workerClaudeA.id))))

        // 其他總指揮（Team B）照舊放行
        XCTAssertEqual(call(["cmd": "handoff_create", "conv": chiefBID, "target": "成員B", "name": "成員B（交接中）", "model": "sonnet"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "handoff_send", "conv": chiefBID, "target": "成員B", "text": "摘要"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "handoff_finish", "conv": chiefBID, "oldID": fx.workerB.id.uuidString, "newID": fx.chiefB.id.uuidString])["ok"] as? Bool, true)
    }

    func testSoloModeBlocksSocketDispatchResumeButKeepsLocalUIPath() throws {
        let fx = try makeFixture()
        let transcript = fx.dir.appendingPathComponent("worker-codex-a.jsonl")
        try Data().write(to: transcript)

        let dispatchID = UUID().uuidString.lowercased()
        let now = Date()
        let outbox = OutboxPersistence(directory: fx.dir, conversationID: fx.workerCodexA.id)
        try outbox.append(
            id: dispatchID,
            text: "請審查 diff",
            wireText: "〔來自總指揮「指揮甲」〕\n請審查 diff",
            quotes: [],
            filePaths: [],
            images: [],
            transcriptURLs: [transcript],
            isCommanderDispatch: true,
            assignerID: fx.chiefA.id,
            waitMode: false,
            createdAt: now
        )
        let idxA = try XCTUnwrap(fx.store.conversations.firstIndex(where: { $0.id == fx.workerCodexA.id }))
        fx.store.conversations[idxA].commanderDispatches = [
            CommanderDispatch(
                messageID: dispatchID,
                assignerID: fx.chiefA.id,
                sequence: 1,
                started: false,
                state: .interruptedUnacked,
                createdAt: now,
                finishedAt: nil,
                excerpt: "請審查 diff",
                waitMode: false,
                transcriptOffsets: [transcript.path: 0],
                parentMessageID: nil,
                resumeMessageID: nil,
                preResumeState: nil
            )
        ]
        fx.store.conversations[idxA].commanderDispatchSequence = 1
        XCTAssertTrue(fx.store.saveNow())

        XCTAssertEqual(fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: true), .changed(enabled: true, chiefID: fx.chiefA.id))

        let chiefAID = fx.chiefA.id.uuidString.lowercased()
        let chiefBID = fx.chiefB.id.uuidString.lowercased()

        // 1) BrowserServer（codenv-todo dispatch resume）擋下同隊呼叫
        let server = BrowserServer()
        server.soloModeGate = { cmd, caller, target, wakeCmd in
            fx.store.soloModeCommandError(cmd: cmd, caller: caller, target: target, wakeCommander: wakeCmd)
        }
        var serverInvoked = 0
        server.dispatchResume = { _, _, _, _, done in
            serverInvoked += 1
            done(["ok": true])
        }
        var serverBlocked: [String: Any] = [:]
        server.handleRequestForTest(["cmd": "dispatch_resume", "conv": chiefAID, "id": dispatchID]) { serverBlocked = $0 }
        XCTAssertEqual(serverBlocked["ok"] as? Bool, false)
        XCTAssertEqual(serverBlocked["error"] as? String, "單聊天室模式中")
        XCTAssertEqual(serverInvoked, 0)

        var serverOther: [String: Any] = [:]
        server.handleRequestForTest(["cmd": "dispatch_resume", "conv": chiefBID, "id": dispatchID]) { serverOther = $0 }
        XCTAssertEqual(serverOther["ok"] as? Bool, true)
        XCTAssertEqual(serverInvoked, 1)

        // 2) Store.executeDispatchResume：.socket 路徑擋下，.localUI 路徑保留
        var deliveredCount = 0
        let runtime = DispatchResumeDeliveryRuntime(
            transcriptURLs: { _ in [transcript] },
            send: { _, _, _, _, _, onBeforeWrite, _ in
                XCTAssertTrue(onBeforeWrite())
                deliveredCount += 1
                return (true, true, nil)
            }
        )

        var socketReply: [String: Any] = [:]
        fx.store.executeDispatchResume(
            auth: .socket(caller: chiefAID),
            idPrefix: dispatchID,
            forceUncertain: false,
            discard: false,
            runtime: runtime
        ) { socketReply = $0 }
        XCTAssertEqual(socketReply["ok"] as? Bool, false)
        XCTAssertEqual(socketReply["error"] as? String, "單聊天室模式中")
        XCTAssertEqual(deliveredCount, 0, "solo 模式下 codenv-todo dispatch_resume 不得續跑送出")

        var localUIReply: [String: Any] = [:]
        fx.store.executeDispatchResume(
            auth: .localUI(targetID: fx.workerCodexA.id),
            idPrefix: dispatchID,
            forceUncertain: false,
            discard: false,
            runtime: runtime
        ) { localUIReply = $0 }
        XCTAssertEqual(localUIReply["ok"] as? Bool, true, "使用者本人在畫面上點按的 localUI 路徑應保留")
        XCTAssertEqual(deliveredCount, 1)
    }

    func testBusyCommanderToggleDefersRestartUntilNextIdleInBothDirections() throws {
        let fx = try makeFixture()
        let session = ChatSession(claudeSession: fx.chiefA.claudeSession, directory: fx.dir.path)
        session.roleProvider = { fx.store.commanderRoleNote(for: fx.chiefA.id, sidebarModeOverride: "commander") }
        session.isRunningForTest = true
        session.outgoingWriteForTest = { _ in true }

        var terminatedCount = 0
        session.onTerminated = { terminatedCount += 1 }

        // 開啟方向：總指揮正在忙時切換開啟 solo，不中斷，等下一輪結束變閒置時補重啟一次
        let msg1 = UUID().uuidString.lowercased()
        XCTAssertTrue(session.send(text: "先做第一輪", images: [], uuid: msg1))
        XCTAssertEqual(session.status, .working)

        XCTAssertEqual(fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: true), .changed(enabled: true, chiefID: fx.chiefA.id))
        XCTAssertFalse(session.restartForSettingChangeIfIdle(), "忙碌中不應立即中斷")
        XCTAssertEqual(terminatedCount, 0)

        session.processClaudeEvent(line: "{}", event: ["type": "user", "isReplay": true, "uuid": msg1])
        XCTAssertEqual(terminatedCount, 0, "尚未結束回合前不應重啟")
        session.processClaudeEvent(line: "{}", event: ["type": "result", "subtype": "success", "is_error": false])
        XCTAssertEqual(session.status, .idle)
        XCTAssertEqual(terminatedCount, 1, "開啟 solo 後下一次閒置應補重啟一次")
        XCTAssertTrue(session.roleProvider?()?.contains("單聊天室模式") == true)

        // 再收到閒置結果不可重複重啟
        session.processClaudeEvent(line: "{}", event: ["type": "result", "subtype": "success", "is_error": false])
        XCTAssertEqual(terminatedCount, 1, "待重啟清掉後不應重複重啟")

        // 關閉方向：總指揮正在忙時切換關閉 solo，同樣在下一次閒置補重啟一次
        let msg2 = UUID().uuidString.lowercased()
        XCTAssertTrue(session.send(text: "再做第二輪", images: [], uuid: msg2))
        XCTAssertEqual(session.status, .working)

        XCTAssertEqual(fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: false), .changed(enabled: false, chiefID: fx.chiefA.id))
        XCTAssertFalse(session.restartForSettingChangeIfIdle(), "忙碌中關閉也不應立即中斷")
        XCTAssertEqual(terminatedCount, 1)

        session.processClaudeEvent(line: "{}", event: ["type": "user", "isReplay": true, "uuid": msg2])
        session.processClaudeEvent(line: "{}", event: ["type": "result", "subtype": "success", "is_error": false])
        XCTAssertEqual(session.status, .idle)
        XCTAssertEqual(terminatedCount, 2, "關閉 solo 後下一次閒置也應補重啟一次")
        XCTAssertFalse(session.roleProvider?()?.contains("單聊天室模式") ?? true)
        XCTAssertFalse(session.pendingSettingRestart)

        // 外部忙碌（例如 ! 指令或背景任務仍在跑，status 已為 idle）：切換時記下待重啟，待外部忙碌結束後於下一則訊息送出前重開一次
        var externalBusy = true
        session.canRestartForSettingChangeProvider = { !externalBusy }
        XCTAssertEqual(fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: true), .changed(enabled: true, chiefID: fx.chiefA.id))
        XCTAssertFalse(session.restartForSettingChangeIfIdle(), "外部忙碌中不應立即重啟")
        XCTAssertTrue(session.pendingSettingRestart)
        XCTAssertEqual(terminatedCount, 2)

        externalBusy = false
        let msg3 = UUID().uuidString.lowercased()
        XCTAssertTrue(session.send(text: "外部任務結束後送下一則", images: [], uuid: msg3))
        XCTAssertEqual(terminatedCount, 3, "外部忙碌結束後，下一則訊息送出前應補重啟一次")
        XCTAssertFalse(session.pendingSettingRestart)
    }

    // MARK: - 9. 缺口回歸驗證：touch 延遲重試重查與 send/touch/wake 前綴碰撞 fail-closed

    func testTouchDelayedRetryRechecksSoloModeBeforeStarting() throws {
        let fx = try makeFixture()
        let chiefAID = fx.chiefA.id.uuidString.lowercased()
        let fixedNow = Date(timeIntervalSince1970: 1_765_100_000)

        var startCalls = 0
        var scheduledCount = 0
        var pendingRetry: (() -> Void)?
        var woken: Set<UUID> = []

        let runtime = TouchRuntime(
            isPlaced: { _ in false },
            markWoken: { woken.insert($0) },
            unmarkWoken: { woken.remove($0) },
            resetIdleTimer: { _ in },
            isRunning: { _ in false },
            currentPID: { _ in 8888 },
            registration: { TouchRegistration(pid: 8888, name: $0.title) },
            tryStart: { _ in
                startCalls += 1
                return startCalls == 1 ? .liveElsewhere(pid: 9001) : .started
            },
            scheduleAfter: { _, block in
                scheduledCount += 1
                pendingRetry = block
            },
            now: { fixedNow }
        )

        // 1) solo 關閉時對同隊成員執行 touch，首次回 .liveElsewhere 進入延遲重試
        var sameTeamReply: [String: Any]?
        fx.store.executeTouch(name: "副把手A", caller: chiefAID, runtime: runtime) { sameTeamReply = $0 }
        XCTAssertEqual(startCalls, 1)
        XCTAssertEqual(scheduledCount, 1)
        XCTAssertNil(sameTeamReply, "尚未觸發延遲重試前不應提早回傳")
        XCTAssertTrue(woken.contains(fx.workerClaudeA.id))

        // 2) 等待重試期間開啟 solo 模式
        XCTAssertEqual(
            fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: true),
            .changed(enabled: true, chiefID: fx.chiefA.id)
        )

        // 3) 觸發延遲重試：必須重查 solo 閘門，不得再呼叫 tryStart，停止重試並回「單聊天室模式中」
        let retry = try XCTUnwrap(pendingRetry)
        pendingRetry = nil
        retry()

        XCTAssertEqual(sameTeamReply?["ok"] as? Bool, false)
        XCTAssertEqual(sameTeamReply?["error"] as? String, "單聊天室模式中")
        XCTAssertEqual(startCalls, 1, "solo 開啟後重試不得再次呼叫 tryStart")
        XCTAssertEqual(scheduledCount, 1, "solo 開啟後不得繼續排程重試")
        XCTAssertFalse(woken.contains(fx.workerClaudeA.id), "中止重試時應清掉 woken 標記")

        // 4) 對自己與其他總指揮：即使等待重試期間開啟 solo，重試仍照舊放行
        XCTAssertEqual(
            fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: false),
            .changed(enabled: false, chiefID: fx.chiefA.id)
        )
        startCalls = 0
        scheduledCount = 0
        pendingRetry = nil
        var otherCommanderReply: [String: Any]?
        fx.store.executeTouch(name: "總指揮B", caller: chiefAID, runtime: runtime) { otherCommanderReply = $0 }
        XCTAssertEqual(startCalls, 1)
        XCTAssertNil(otherCommanderReply)

        XCTAssertEqual(
            fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: true),
            .changed(enabled: true, chiefID: fx.chiefA.id)
        )
        let otherRetry = try XCTUnwrap(pendingRetry)
        pendingRetry = nil
        otherRetry()
        XCTAssertEqual(otherCommanderReply?["ok"] as? Bool, true, "對其他總指揮的重試不應被 solo 模式擋下")
        XCTAssertEqual(startCalls, 2)
    }

    func testSoloModeSendGateFailsClosedOnIDPrefixCollisionAcrossAreas() throws {
        let fx = try makeFixture()

        var leadA1 = Conversation(projectID: fx.projectA.id, title: "前端區長")
        leadA1.id = UUID(uuidString: "beef0000-1111-4111-8111-111111111111")!
        leadA1.groupID = fx.areaA1.id

        var workerArea1 = Conversation(projectID: fx.projectA.id, title: "前端審查")
        workerArea1.id = UUID(uuidString: "dead1111-1111-4111-8111-111111111111")!
        workerArea1.groupID = fx.areaA1.id
        workerArea1.model = "codex:gpt-6.3-astra"

        var workerArea2 = Conversation(projectID: fx.projectA.id, title: "後端審查")
        workerArea2.id = UUID(uuidString: "dead2222-2222-4222-8222-222222222222")!
        workerArea2.groupID = fx.areaA2.id
        workerArea2.model = "codex:gpt-6.3-astra"

        var workerSamePrefixAsLead = Conversation(projectID: fx.projectA.id, title: "跨區同前綴")
        workerSamePrefixAsLead.id = UUID(uuidString: "beef2222-2222-4222-8222-222222222222")!
        workerSamePrefixAsLead.groupID = fx.areaA2.id
        workerSamePrefixAsLead.model = "codex:gpt-6.3-astra"

        var dupInTeamA = Conversation(projectID: fx.projectA.id, title: "跨隊同名")
        dupInTeamA.groupID = fx.rootA.id
        var dupInTeamB = Conversation(projectID: fx.projectB.id, title: "跨隊同名")
        dupInTeamB.groupID = fx.rootB.id

        fx.store.conversations.append(contentsOf: [
            leadA1, workerArea1, workerArea2, workerSamePrefixAsLead, dupInTeamA, dupInTeamB,
        ])
        if let idx = fx.store.groups.firstIndex(where: { $0.id == fx.areaA1.id }) {
            fx.store.groups[idx].areaLeadID = leadA1.id
        }

        XCTAssertEqual(
            fx.store.setCommanderSoloMode(fx.sessionA.id, enabled: true),
            .changed(enabled: true, chiefID: fx.chiefA.id)
        )

        let leadA1ID = leadA1.id.uuidString.lowercased()
        let chiefAID = fx.chiefA.id.uuidString.lowercased()
        let chiefBID = fx.chiefB.id.uuidString.lowercased()

        // 確認後端區長解析會以 "dead" 唯一命中本區的 workerArea1
        let leadCtx = try XCTUnwrap(fx.store.areaLeadContext(caller: leadA1ID))
        let (resolved, resolveErr) = fx.store.areaLeadTarget("dead", context: leadCtx)
        XCTAssertNil(resolveErr)
        XCTAssertEqual(resolved?.id, workerArea1.id)

        // 1) 全隊內 "dead" 同時符合 areaA1 與 areaA2 成員：send 閘門必須 fail-closed 拒絕
        let server = BrowserServer()
        server.soloModeGate = { cmd, caller, target, wakeCmd in
            fx.store.soloModeCommandError(cmd: cmd, caller: caller, target: target, wakeCommander: wakeCmd)
        }
        var invoked: [String] = []
        server.sendChat = { _, target, _, _, _, _, _, _, _, done in
            invoked.append("send:\(target)")
            done(["ok": true])
        }
        server.touch = { name, _, done in
            invoked.append("touch:\(name)")
            done(["ok": true])
        }
        server.wake = { name, _, done in
            invoked.append("wake:\(name)")
            done(["ok": true])
        }

        func call(_ req: [String: Any]) -> [String: Any] {
            var out: [String: Any] = [:]
            server.handleRequestForTest(req) { out = $0 }
            return out
        }

        let rPrefixCollision = call(["cmd": "send", "conv": leadA1ID, "target": "dead", "text": "bypass"])
        XCTAssertEqual(rPrefixCollision["ok"] as? Bool, false)
        XCTAssertEqual(rPrefixCollision["error"] as? String, "單聊天室模式中")

        // 2) 呼叫者自己與同隊其他成員共享 4 碼前綴 "beef" 時，同樣 fail-closed 拒絕
        let rSelfAndOtherCollision = call(["cmd": "send", "conv": leadA1ID, "target": "beef", "text": "ambiguous"])
        XCTAssertEqual(rSelfAndOtherCollision["ok"] as? Bool, false)
        XCTAssertEqual(rSelfAndOtherCollision["error"] as? String, "單聊天室模式中")

        // 3) touch／wake 目標若能對到任何同隊其他成員（即使與別隊同名不唯一）也 fail-closed 拒絕
        let rTouchDup = call(["cmd": "touch", "conv": chiefAID, "name": "跨隊同名"])
        XCTAssertEqual(rTouchDup["ok"] as? Bool, false)
        XCTAssertEqual(rTouchDup["error"] as? String, "單聊天室模式中")

        let rWakeDup = call(["cmd": "wake", "conv": chiefAID, "name": "跨隊同名"])
        XCTAssertEqual(rWakeDup["ok"] as? Bool, false)
        XCTAssertEqual(rWakeDup["error"] as? String, "單聊天室模式中")

        let rWakeLeadPrefix = call(["cmd": "wake", "conv": leadA1ID, "name": "dead"])
        XCTAssertEqual(rWakeLeadPrefix["ok"] as? Bool, false)
        XCTAssertEqual(rWakeLeadPrefix["error"] as? String, "單聊天室模式中")

        XCTAssertTrue(invoked.isEmpty, "所有被 fail-closed 擋下的指令不得呼叫後端")

        // 4) 對自己（self／標題／唯一前綴）與對其他總指揮照舊放行
        XCTAssertEqual(call(["cmd": "send", "conv": leadA1ID, "target": "self", "text": "note"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "send", "conv": leadA1ID, "target": "前端區長", "text": "note"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "send", "conv": leadA1ID, "target": "beef0000", "text": "note"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "touch", "conv": chiefAID, "name": "總指揮A"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "touch", "conv": chiefAID, "name": "總指揮B"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "wake", "conv": chiefAID, "name": "總指揮B"])["ok"] as? Bool, true)
        XCTAssertEqual(call(["cmd": "send", "conv": chiefBID, "target": "成員B", "text": "ok"])["ok"] as? Bool, true)
    }
}
