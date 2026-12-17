import AppKit
import Darwin
import Foundation
import XCTest
@testable import Workbench

/// 健康檢查 G1（Store / Groups / CommanderMigration / MoveFolder / DetachedWindow）1～8 條確定性重現測試。
/// 每條測試皆斷言「正確行為」（現行紅燈、修復後轉綠），全程隔離於暫存目錄與測試後還原偏好，絕不碰正式資料。
final class Health0919StoreTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var protectedPathsToRestore: [URL] = []

    // Prefs.shared 與 appDefaults 原始狀態備份（tearDown 完整還原）
    private var savedSidebarMode: String = "commander"
    private var hadSidebarModeKey = false
    private var savedWebFeaturesEnabled: Bool = false
    private var hadWebFeaturesEnabledKey = false
    private var savedDefaultModel: String?
    private var hadDefaultModelKey = false
    private var savedDefaultEffort: String?
    private var hadDefaultEffortKey = false
    private var savedChildMemoryWriteGuard: Bool = true
    private var hadChildMemoryWriteGuardKey = false

    private let rawDefaultsKeys: [String] = [
        "workspaceArea",
        Store.commanderMigrationDoneKey,
        "commanderKindsMigrated.1",
        Store.hydrogenModelMigrationDoneKey,
        "codeLabGroupCreated",
        "areaSession.home",
        "areaSession.codelab",
    ]
    private var savedRawDefaults: [String: Any?] = [:]

    // 靜態全域狀態備份
    private var savedStoreClosed: [Store.Closed] = []
    private var savedEmptySlots: Set<UUID> = []
    private var savedLayoutLoaded = false
    private var savedMoving: Set<UUID> = []

    override func setUp() {
        super.setUp()
        EventLog.testSink = { _, _ in }

        hadSidebarModeKey = appDefaults.object(forKey: "sidebarMode") != nil
        savedSidebarMode = Prefs.shared.sidebarMode
        hadWebFeaturesEnabledKey = appDefaults.object(forKey: "webFeaturesEnabled") != nil
        savedWebFeaturesEnabled = Prefs.shared.webFeaturesEnabled
        hadDefaultModelKey = appDefaults.object(forKey: "defaultModel") != nil
        savedDefaultModel = Prefs.shared.defaultModel
        hadDefaultEffortKey = appDefaults.object(forKey: "defaultEffort") != nil
        savedDefaultEffort = Prefs.shared.defaultEffort
        hadChildMemoryWriteGuardKey = appDefaults.object(forKey: "childMemoryWriteGuard") != nil
        savedChildMemoryWriteGuard = Prefs.shared.childMemoryWriteGuard

        savedRawDefaults = [:]
        for key in rawDefaultsKeys {
            savedRawDefaults[key] = appDefaults.object(forKey: key)
        }

        // 預設從首頁啟動並鎖住私人版一次性總指揮遷移，避免非 H06 測試受外部偏好影響；H06 會在測試內顯式開啟。
        appDefaults.set("home", forKey: "workspaceArea")
        appDefaults.set(true, forKey: Store.commanderMigrationDoneKey)
        appDefaults.set(true, forKey: Store.hydrogenModelMigrationDoneKey)

        savedStoreClosed = Store.closed
        savedEmptySlots = Store.emptySlots
        savedLayoutLoaded = Store.layoutLoaded
        savedMoving = ConversationMover.moving
        Store.closed = []
        Store.emptySlots = []
        Store.layoutLoaded = false
        ConversationMover.moving = []
    }

    override func tearDown() {
        EventLog.testSink = nil

        Store.closed = savedStoreClosed
        Store.emptySlots = savedEmptySlots
        Store.layoutLoaded = savedLayoutLoaded
        ConversationMover.moving = savedMoving

        if Prefs.shared.sidebarMode != savedSidebarMode {
            Prefs.shared.sidebarMode = savedSidebarMode
        }
        if !hadSidebarModeKey {
            appDefaults.removeObject(forKey: "sidebarMode")
        }

        if Prefs.shared.webFeaturesEnabled != savedWebFeaturesEnabled {
            Prefs.shared.webFeaturesEnabled = savedWebFeaturesEnabled
        }
        if !hadWebFeaturesEnabledKey {
            appDefaults.removeObject(forKey: "webFeaturesEnabled")
        }

        if Prefs.shared.defaultModel != savedDefaultModel {
            Prefs.shared.defaultModel = savedDefaultModel
        }
        if !hadDefaultModelKey {
            appDefaults.removeObject(forKey: "defaultModel")
        }

        if Prefs.shared.defaultEffort != savedDefaultEffort {
            Prefs.shared.defaultEffort = savedDefaultEffort
        }
        if !hadDefaultEffortKey {
            appDefaults.removeObject(forKey: "defaultEffort")
        }

        if Prefs.shared.childMemoryWriteGuard != savedChildMemoryWriteGuard {
            Prefs.shared.childMemoryWriteGuard = savedChildMemoryWriteGuard
        }
        if !hadChildMemoryWriteGuardKey {
            appDefaults.removeObject(forKey: "childMemoryWriteGuard")
        }

        for key in rawDefaultsKeys {
            if let value = savedRawDefaults[key] ?? nil {
                appDefaults.set(value, forKey: key)
            } else {
                appDefaults.removeObject(forKey: key)
            }
        }
        savedRawDefaults = [:]

        for url in protectedPathsToRestore {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        }
        protectedPathsToRestore.removeAll()

        for dir in tempDirs {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeTempDir(_ label: String) throws -> URL {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let dir = base.appendingPathComponent("health0919-\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeTheme() -> Theme {
        Theme(
            font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
            boldFont: NSFont.monospacedSystemFont(ofSize: 14, weight: .bold),
            lineSpacing: 1,
            light: Theme.defaultLight,
            dark: Theme.defaultDark
        )
    }

    private struct RawStateSnapshot: Codable {
        var projects: [Project]
        var conversations: [Conversation]
        var sessions: [SessionLayout]? = nil
        var groups: [ConvGroup]? = nil
    }

    private func writeStateJSON(
        in dir: URL,
        filename: String,
        projects: [Project],
        conversations: [Conversation],
        sessions: [SessionLayout]? = nil,
        groups: [ConvGroup]? = nil
    ) throws -> URL {
        let snap = RawStateSnapshot(projects: projects, conversations: conversations, sessions: sessions, groups: groups)
        let data = try JSONEncoder().encode(snap)
        let url = dir.appendingPathComponent(filename)
        try data.write(to: url)
        return url
    }

    private func readStateSnapshot(at url: URL) throws -> RawStateSnapshot {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(RawStateSnapshot.self, from: data)
    }

    @MainActor
    private func firstChatPane(in view: NSView) -> ChatPane? {
        if let pane = view as? ChatPane { return pane }
        for sub in view.subviews {
            if let found = firstChatPane(in: sub) { return found }
        }
        return nil
    }

    // MARK: - 1. 移動聊天室或刪組後，已不屬於該總指揮的聊天室不應仍保有總指揮四項特權

    @MainActor
    func testH01a_movedChiefLosesCommanderPrivileges() throws {
        _ = NSApplication.shared
        Prefs.shared.sidebarMode = "commander"
        Prefs.shared.childMemoryWriteGuard = true

        let stateDir = try makeTempDir("h01a-state")
        let projectsRoot = try makeTempDir("h01a-projects")
        let projADir = projectsRoot.appendingPathComponent("projA", isDirectory: true)
        let projBDir = projectsRoot.appendingPathComponent("projB", isDirectory: true)
        let newCmdDir = projectsRoot.appendingPathComponent("unauth-cmd", isDirectory: true)
        for d in [projADir, projBDir, newCmdDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let store = Store(directory: stateDir)
        let groupA = ConvGroup(name: "指揮甲組")
        let groupB = ConvGroup(name: "指揮乙組")
        let projA = Project(name: "projA", path: projADir.path, groupID: groupA.id)
        let projB = Project(name: "projB", path: projBDir.path, groupID: groupB.id)

        var chiefA = Conversation(projectID: projA.id, title: "甲總指揮")
        chiefA.groupID = groupA.id
        chiefA.renamed = true
        chiefA.order = 0

        var chiefB = Conversation(projectID: projB.id, title: "乙總指揮")
        chiefB.groupID = groupB.id
        chiefB.renamed = true
        chiefB.order = 1

        let winA = WindowLayout(name: "1", root: .leaf(chiefA.id), focused: chiefA.id)
        let winB = WindowLayout(name: "1", root: .leaf(chiefB.id), focused: chiefB.id)
        let sessionA = SessionLayout(name: "指揮甲", windows: [winA], current: winA.id, groups: [groupA.id], chief: chiefA.id)
        let sessionB = SessionLayout(name: "指揮乙", windows: [winB], current: winB.id, groups: [groupB.id], chief: chiefB.id)

        store.groups = [groupA, groupB]
        store.projects = [projA, projB]
        store.conversations = [chiefA, chiefB]
        store.sessions = [sessionA, sessionB]
        store.currentSession = sessionA.id
        XCTAssertTrue(store.saveNow())

        // 透過側欄「移到…」路徑把甲的總指揮聊天室移到乙的分組
        store.move(chiefA.id, toGroup: groupB.id)
        XCTAssertEqual(store.commander(of: chiefA.id)?.id, sessionB.id, "測試前提：移組後該聊天室應歸屬總指揮乙")

        // 1) commander new 身分檢查必須拒絕，且不得建立新總指揮
        let sessionCountBefore = store.sessions.count
        let createRes = store.createCommanderOnlyNew(.init(
            caller: chiefA.id.uuidString,
            name: "越權新指揮",
            dir: newCmdDir.path,
            projectsRoot: projectsRoot.path,
            defaultModelOverride: .some(nil),
            defaultEffortOverride: .some(nil)
        ))
        XCTAssertEqual(
            createRes.reply["ok"] as? Bool,
            false,
            "已移出原總指揮的聊天室不得通過 commander new 身分檢查（實際回應：\(createRes.reply)）"
        )
        XCTAssertEqual(store.sessions.count, sessionCountBefore, "身分遭拒後不得新增總指揮 Session")

        // 2) 共用記憶寫入保護：Workspace 綁定的 isCommanderChatProvider 必須回傳 false（啟用寫入限制）
        let ws = Workspace(store: store, theme: makeTheme())
        defer { ws.close(chiefA.id) }
        let movedConv = try XCTUnwrap(store.conversation(chiefA.id))
        let pane = try XCTUnwrap(ws.pane(for: movedConv) as? ChatPane)
        XCTAssertFalse(
            pane.session.isCommanderChatProvider?() ?? false,
            "已移出原總指揮的聊天室不應被視為總指揮聊天室而關閉共用記憶寫入保護"
        )

        // 3) 額度自動續做資格（quotaWakeRole）必須為 nil
        XCTAssertNil(
            store.quotaWakeRole(for: chiefA.id),
            "已移出原總指揮的聊天室不得保有總指揮額度自動續做資格"
        )

        // 4) 系統角色提示（commanderRoleNote）必須為 nil
        XCTAssertNil(
            store.commanderRoleNote(for: chiefA.id),
            "已移出原總指揮的聊天室不得再收到舊總指揮的角色系統提示"
        )
    }

    @MainActor
    func testH01b_removedGroupInheritedChiefLosesCommanderPrivileges() throws {
        _ = NSApplication.shared
        Prefs.shared.sidebarMode = "commander"
        Prefs.shared.childMemoryWriteGuard = true

        let stateDir = try makeTempDir("h01b-state")
        let projectsRoot = try makeTempDir("h01b-projects")
        let projADir = projectsRoot.appendingPathComponent("projA", isDirectory: true)
        let projBDir = projectsRoot.appendingPathComponent("projB", isDirectory: true)
        let newCmdDir = projectsRoot.appendingPathComponent("unauth-cmd", isDirectory: true)
        for d in [projADir, projBDir, newCmdDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let store = Store(directory: stateDir)
        let groupA = ConvGroup(name: "指揮甲組")
        let otherGroup = ConvGroup(name: Store.otherGroupName)
        let projA = Project(name: "projA", path: projADir.path, groupID: groupA.id)
        let projB = Project(name: "projB", path: projBDir.path, groupID: otherGroup.id)

        var chiefA = Conversation(projectID: projA.id, title: "甲總指揮")
        chiefA.groupID = groupA.id
        chiefA.renamed = true
        chiefA.order = 0

        var chiefOther = Conversation(projectID: projB.id, title: "其他總指揮")
        chiefOther.groupID = otherGroup.id
        chiefOther.renamed = true
        chiefOther.order = 1

        let winA = WindowLayout(name: "1", root: .leaf(chiefA.id), focused: chiefA.id)
        let winOther = WindowLayout(name: "1", root: .leaf(chiefOther.id), focused: chiefOther.id)
        let sessionA = SessionLayout(name: "指揮甲", windows: [winA], current: winA.id, groups: [groupA.id], chief: chiefA.id)
        let sessionOther = SessionLayout(name: "其他", windows: [winOther], current: winOther.id, groups: [otherGroup.id], chief: chiefOther.id)

        store.groups = [groupA, otherGroup]
        store.projects = [projA, projB]
        store.conversations = [chiefA, chiefOther]
        store.sessions = [sessionA, sessionOther]
        store.currentSession = sessionA.id
        XCTAssertTrue(store.saveNow())

        // 走一次 move 到同專案預設組，使 chiefA.groupID 依 Groups.swift:120 變成 nil（繼承 projA.groupID）
        store.move(chiefA.id, toGroup: groupA.id)
        XCTAssertNil(store.conversation(chiefA.id)?.groupID, "測試前提：與專案預設組相同時 groupID 應為 nil")
        XCTAssertEqual(store.commander(of: chiefA.id)?.id, sessionA.id)

        // 刪除分組 A：chiefA 落入 fallback（「其他」總指揮）
        store.removeGroup(groupA.id)
        XCTAssertEqual(store.commander(of: chiefA.id)?.id, sessionOther.id, "測試前提：刪組後該聊天室應落入其他總指揮")

        // 驗證四道權限邊界均不可再把 chiefA 視為總指揮
        let createRes = store.createCommanderOnlyNew(.init(
            caller: chiefA.id.uuidString,
            name: "越權新指揮乙",
            dir: newCmdDir.path,
            projectsRoot: projectsRoot.path,
            defaultModelOverride: .some(nil),
            defaultEffortOverride: .some(nil)
        ))
        XCTAssertEqual(
            createRes.reply["ok"] as? Bool,
            false,
            "刪組後已落入其他總指揮的舊 chief 不得通過 commander new 身分檢查（實際回應：\(createRes.reply)）"
        )

        let ws = Workspace(store: store, theme: makeTheme())
        defer { ws.close(chiefA.id) }
        let movedConv = try XCTUnwrap(store.conversation(chiefA.id))
        let pane = try XCTUnwrap(ws.pane(for: movedConv) as? ChatPane)
        XCTAssertFalse(
            pane.session.isCommanderChatProvider?() ?? false,
            "刪組後已落入其他總指揮的舊 chief 不得繞過共用記憶寫入保護"
        )
        XCTAssertNil(
            store.quotaWakeRole(for: chiefA.id),
            "刪組後已落入其他總指揮的舊 chief 不得保有額度續做資格"
        )
        XCTAssertNil(
            store.commanderRoleNote(for: chiefA.id),
            "刪組後已落入其他總指揮的舊 chief 不得再拿到舊總指揮的角色系統提示"
        )
    }

    // MARK: - 2. 獨立視窗內對話換工作資料夾後必須刷新獨立視窗的 WindowHost

    @MainActor
    func testH02_moveFolderInvalidatesDetachedWindowHost() throws {
        _ = NSApplication.shared
        let stateDir = try makeTempDir("h02-state")
        let oldDir = try makeTempDir("h02-old")
        let newDir = try makeTempDir("h02-new")

        let store = Store(directory: stateDir)
        let oldProj = store.addProject(path: oldDir.path)
        let newProj = store.addProject(path: newDir.path)
        let mainConv = store.createConversation(in: oldProj.id)
        let detachedConv = store.createConversation(in: oldProj.id)

        let mainWin = WindowLayout(name: "1", root: .leaf(mainConv.id), focused: mainConv.id)
        let detachedWin = WindowLayout(name: "2", root: .leaf(detachedConv.id), focused: detachedConv.id, detached: true)
        let session = SessionLayout(name: "main", windows: [mainWin, detachedWin], current: mainWin.id)
        store.sessions = [session]
        store.currentSession = session.id

        let workspace = Workspace(store: store, theme: makeTheme())
        defer {
            workspace.close(detachedConv.id)
            workspace.close(mainConv.id)
        }

        let mainHost = WindowHost(store: store, workspace: workspace)
        let detachedHost = WindowHost(store: store, workspace: workspace, boundWindow: detachedWin.id)

        // 載入並渲染獨立視窗（boundWindow != nil，不會觸發主視窗右欄與計時器單例）
        _ = detachedHost.view
        detachedHost.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        detachedHost.render()

        let oldPane = try XCTUnwrap(firstChatPane(in: detachedHost.view), "測試前提：獨立視窗應已建出 ChatPane")
        XCTAssertEqual(oldPane.session.directory, oldDir.path)
        XCTAssertTrue((workspace.panes[detachedConv.id] as? ChatPane) === oldPane)

        // 模擬 MoveFolder.swift 關閉舊格並把對話切到新專案資料夾
        workspace.close(detachedConv.id)
        if let idx = store.conversations.firstIndex(where: { $0.id == detachedConv.id }) {
            store.conversations[idx].projectID = newProj.id
        }
        XCTAssertNil(workspace.panes[detachedConv.id], "測試前提：workspace.close 後舊 pane 已從 workspace.panes 移除")

        // 透過 MoveFolder 的接縫決定要刷新哪些 WindowHost 並執行 invalidate
        let hostsToInvalidate = MainWindowController.hostsToInvalidateAfterMove(
            conversationID: detachedConv.id,
            mainHost: mainHost,
            detachedHosts: [detachedHost]
        )
        for target in hostsToInvalidate {
            target.invalidate(detachedConv.id)
        }
        detachedHost.render()

        XCTAssertTrue(
            hostsToInvalidate.contains(where: { $0 === detachedHost }),
            "換工作資料夾後必須一併通知包含該對話的獨立視窗 WindowHost"
        )
        let rebuiltPane = try XCTUnwrap(firstChatPane(in: detachedHost.view))
        XCTAssertFalse(
            rebuiltPane === oldPane,
            "獨立視窗不得保留已被 workspace.close 終止的孤兒 ChatPane"
        )
        XCTAssertEqual(
            rebuiltPane.session.directory,
            newDir.path,
            "獨立視窗內的 ChatPane 必須重建並指向新工作資料夾，避免在舊資料夾分裂紀錄"
        )
        XCTAssertTrue(
            (workspace.panes[detachedConv.id] as? ChatPane) === rebuiltPane,
            "獨立視窗重建後的 ChatPane 必須重新註冊進 workspace.panes，維持燈號與 ⌘Q 保護"
        )
    }

    // MARK: - 3. 0 byte 且無讀取權限的 state.json 不得繞過還原與保護、不得覆蓋 state.json.bak

    func testH03a_unreadableZeroByteStatePreservesValidBackup() throws {
        let dir = try makeTempDir("h03a-state")
        let proj = Project(name: "ImportantProject", path: dir.path)
        let conv = Conversation(projectID: proj.id, title: "重要對話")

        let bakURL = try writeStateJSON(in: dir, filename: "state.json.bak", projects: [proj], conversations: [conv])
        let stateURL = dir.appendingPathComponent("state.json")
        try Data().write(to: stateURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: stateURL.path)
        protectedPathsToRestore.append(stateURL)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: stateURL.path)
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: stateURL.path))
        XCTAssertNil(try? Data(contentsOf: stateURL), "測試前提：0o000 的 0 byte state.json 應無法讀取")

        let store = Store(directory: dir)
        XCTAssertTrue(
            !store.projects.isEmpty || store.isSaveProtected,
            "0 byte 無讀取權限的 state.json 搭配有效 state.json.bak 時，必須還原備份或進入保護模式，不得以未保護空狀態啟動"
        )

        // 模擬同一次執行中連續兩次存檔
        _ = store.saveNow()
        _ = store.saveNow()

        let bakAfter = try readStateSnapshot(at: bakURL)
        XCTAssertTrue(
            bakAfter.projects.contains(where: { $0.id == proj.id }),
            "兩次 saveNow() 後不得把唯一有效的 state.json.bak 專案資料覆蓋成空狀態"
        )
        XCTAssertTrue(
            bakAfter.conversations.contains(where: { $0.id == conv.id }),
            "兩次 saveNow() 後不得把唯一有效的 state.json.bak 對話資料覆蓋成空狀態"
        )
    }

    func testH03b_unreadableZeroByteStateProtectsCorruptBackup() throws {
        let dir = try makeTempDir("h03b-state")
        let bakURL = dir.appendingPathComponent("state.json.bak")
        let corruptBackup = Data("{corrupt-backup-must-survive".utf8)
        try corruptBackup.write(to: bakURL)

        let stateURL = dir.appendingPathComponent("state.json")
        try Data().write(to: stateURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: stateURL.path)
        protectedPathsToRestore.append(stateURL)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: stateURL.path)
        }

        XCTAssertNil(try? Data(contentsOf: stateURL), "測試前提：0o000 的 0 byte state.json 應無法讀取")

        let store = Store(directory: dir)
        XCTAssertTrue(store.isSaveProtected, "主檔為 0 byte 無讀取權限且備份非空損壞時，必須進入保護模式")
        XCTAssertTrue(store.loadFailed, "主檔為 0 byte 無讀取權限且備份不可還原時，loadFailed 必須為 true")

        XCTAssertFalse(store.saveNow(), "保護模式下第一次 saveNow() 不得寫入")
        XCTAssertFalse(store.saveNow(), "保護模式下第二次 saveNow() 不得寫入")
        XCTAssertEqual(
            try Data(contentsOf: bakURL),
            corruptBackup,
            "非空損壞待搶救的 state.json.bak 不得被空狀態覆蓋"
        )
    }

    // MARK: - 4. 程式碼學習專區為唯一分組時，fallbackGroupID 與 removeGroup 不得回退選到它

    func testH04a_codeLabAsOnlyGroupDoesNotHijackFallbackOrShow() throws {
        let dir = try makeTempDir("h04a-state")
        let projDir = try makeTempDir("h04a-proj")

        let store = Store(directory: dir)
        store.area = "home"
        let proj = store.addProject(path: projDir.path)
        let conv = store.createConversation(in: proj.id)
        XCTAssertNil(conv.groupID)
        XCTAssertNil(store.project(proj.id)?.groupID)

        // 建立唯一分組「程式碼學習專區」
        let codeLab = store.addGroup(named: Store.codeLabGroupName)
        XCTAssertEqual(store.groups.map(\.id), [codeLab.id])

        let currentConv = try XCTUnwrap(store.conversation(conv.id))
        XCTAssertNotEqual(
            store.fallbackGroupID,
            codeLab.id,
            "僅有程式碼學習專區時，fallbackGroupID 不得回退選到程式碼學習專區"
        )
        XCTAssertNotEqual(
            store.groupOf(currentConv),
            codeLab.id,
            "首頁未分組對話不得被歸類進程式碼學習專區"
        )
        XCTAssertFalse(
            store.wantsCodeLab(currentConv),
            "首頁一般對話的 wantsCodeLab 必須為 false"
        )
        XCTAssertFalse(
            store.conversations(inGroup: codeLab.id).contains(where: { $0.id == conv.id }),
            "首頁一般對話不得混進程式碼學習專區的練習清單"
        )

        store.show(conv.id)
        XCTAssertEqual(
            store.area,
            "home",
            "在首頁點開一般對話不得被強制切到程式碼學習專區"
        )
    }

    func testH04b_removeLastRegularGroupDoesNotWriteCodeLabGroupID() throws {
        let dir = try makeTempDir("h04b-state")
        let projDir = try makeTempDir("h04b-proj")

        let store = Store(directory: dir)
        let work = store.addGroup(named: "工作")
        let codeLab = store.addGroup(named: Store.codeLabGroupName)
        let proj = store.addProject(path: projDir.path)
        store.setDefaultGroup(proj.id, to: work.id)
        let conv = store.createConversation(in: proj.id)
        if let idx = store.conversations.firstIndex(where: { $0.id == conv.id }) {
            store.conversations[idx].groupID = work.id
        }

        // 刪除最後一個一般分組「工作」
        store.removeGroup(work.id)

        XCTAssertNotEqual(
            store.project(proj.id)?.groupID,
            codeLab.id,
            "刪除最後一個一般分組後，專案的 groupID 不得被永久改寫成程式碼學習專區"
        )
        XCTAssertNotEqual(
            store.conversation(conv.id)?.groupID,
            codeLab.id,
            "刪除最後一個一般分組後，對話的 groupID 不得被永久改寫成程式碼學習專區"
        )
        let updatedConv = try XCTUnwrap(store.conversation(conv.id))
        XCTAssertFalse(
            store.wantsCodeLab(updatedConv),
            "刪除最後一個一般分組後，原本的一般對話不得變成程式碼學習專區對話"
        )
    }

    // MARK: - 5. removeProject 必須排除掛件（isGadget），不得誤刪其他專案活躍框上的掛件

    func testH05_removeProjectPreservesGadgetsStillUsedByOtherProject() throws {
        Prefs.shared.webFeaturesEnabled = true

        // 情境 A：聊天室換工作資料夾到 P2 後，移除看似為空的舊專案 P1
        do {
            let stateDir = try makeTempDir("h05a-state")
            let dir1 = try makeTempDir("h05a-p1")
            let dir2 = try makeTempDir("h05a-p2")

            let store = Store(directory: stateDir)
            let p1 = store.addProject(path: dir1.path)
            let p2 = store.addProject(path: dir2.path)
            let convA = store.createConversation(in: p1.id)
            let savedURL = "https://gemini.google.com/app/h05-moved"
            let gadget = try XCTUnwrap(store.addGadget(.gemini, url: savedURL, to: convA.id))
            let bundleID = try XCTUnwrap(gadget.gadgetOf)

            // 模擬 MoveFolder.swift:156 把 convA 搬到 p2（掛件原本的 projectID 仍為 p1.id）
            if let idx = store.conversations.firstIndex(where: { $0.id == convA.id }) {
                store.conversations[idx].projectID = p2.id
            }
            XCTAssertTrue(store.conversations(in: p1.id).isEmpty, "測試前提：側欄視 p1 為 0 段對話的空專案")

            store.removeProject(p1.id)

            let remainingGadget = store.conversation(gadget.id)
            XCTAssertNotNil(
                remainingGadget,
                "移除已無一般對話的舊專案時，不得刪除仍掛在別專案聊天室框上的掛件"
            )
            XCTAssertEqual(remainingGadget?.browser, savedURL, "掛件保存的網址必須完整保留")
            XCTAssertEqual(store.gadgets(of: bundleID).map(\.id), [gadget.id])
        }

        // 情境 B：P1 的聊天室 A 與 P2 的聊天室 B 共用同一個掛件框，移除 P1 時掛件應隨 B 保留
        do {
            let stateDir = try makeTempDir("h05b-state")
            let dir1 = try makeTempDir("h05b-p1")
            let dir2 = try makeTempDir("h05b-p2")

            let store = Store(directory: stateDir)
            let p1 = store.addProject(path: dir1.path)
            let p2 = store.addProject(path: dir2.path)
            let convA = store.createConversation(in: p1.id)
            let convB = store.createConversation(in: p2.id)
            let savedURL = "https://notebooklm.google.com/notebook/h05-shared"
            let gadget = try XCTUnwrap(store.addGadget(.notebooklm, url: savedURL, to: convA.id))
            let bundleID = try XCTUnwrap(gadget.gadgetOf)
            store.setBundle(convB.id, bundleID)

            store.removeProject(p1.id)

            XCTAssertNil(store.conversation(convA.id), "p1 自身的一般聊天室應被移除")
            XCTAssertNotNil(store.conversation(convB.id), "p2 的聊天室應保留")
            XCTAssertEqual(
                store.conversation(gadget.id)?.browser,
                savedURL,
                "掛件框仍有其他專案聊天室成員時，移除 p1 不得刪掉該框上的掛件"
            )
            XCTAssertEqual(store.gadgets(of: bundleID).map(\.id), [gadget.id])
        }
    }

    // MARK: - 7. ConversationMover.move 複製子目錄途中失敗必須清理半套目的地目錄

    func testH07_moveCleansPartialDestinationDirectoryAfterCopyFailure() throws {
        let projectsRoot = try makeTempDir("h07-projects")
        let sid = UUID()
        let id = sid.uuidString.lowercased()
        let fromPath = "/virtual/h07-from-\(id)"
        let toPath = "/virtual/h07-to-\(id)"

        let fm = FileManager.default
        let oldDir = projectsRoot.appendingPathComponent(ConversationMover.slug(fromPath), isDirectory: true)
        let newDir = projectsRoot.appendingPathComponent(ConversationMover.slug(toPath), isDirectory: true)
        let oldSubdir = oldDir.appendingPathComponent(id, isDirectory: true)
        try fm.createDirectory(at: oldSubdir, withIntermediateDirectories: true)

        let oldJsonl = oldDir.appendingPathComponent(id + ".jsonl")
        let okFile = oldSubdir.appendingPathComponent("01_ok.txt")
        let denyFile = oldSubdir.appendingPathComponent("02_deny.txt")
        let jsonlData = Data("{\"type\":\"user\"}\n".utf8)
        let okData = Data("readable".utf8)
        let denyData = Data("secret-until-chmod".utf8)
        try jsonlData.write(to: oldJsonl)
        try okData.write(to: okFile)
        try denyData.write(to: denyFile)

        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: denyFile.path)
        protectedPathsToRestore.append(denyFile)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: denyFile.path)
        }
        XCTAssertNil(try? Data(contentsOf: denyFile), "測試前提：0o000 的子檔應不可讀取")

        // 第一次搬移：複製 jsonl 成功，複製子目錄途中因 02_deny.txt 無權限拋錯
        do {
            try ConversationMover.move(
                session: sid,
                from: fromPath,
                to: toPath,
                projectsRoot: projectsRoot,
                trashOldItems: false
            )
            XCTFail("子目錄含不可讀檔案時，第一次 move 應失敗拋錯")
        } catch ConversationMover.Failure.exists(let path) {
            XCTFail("目的地原本為空，不應拋出 Failure.exists(\(path))")
        } catch {
            // 預期因複製失敗拋錯
        }

        let newJsonl = newDir.appendingPathComponent(id + ".jsonl")
        let newSubdir = newDir.appendingPathComponent(id, isDirectory: true)
        XCTAssertFalse(
            fm.fileExists(atPath: newJsonl.path),
            "失敗回滾後目的地不應殘留 jsonl"
        )
        XCTAssertFalse(
            fm.fileExists(atPath: newSubdir.path),
            "複製子目錄途中失敗回滾後，目的地不得殘留半套子目錄（否則後續重試永遠卡在 Failure.exists）"
        )

        // 修復權限後重試搬移：必須成功，不可卡在 Failure.exists
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: denyFile.path)
        do {
            try ConversationMover.move(
                session: sid,
                from: fromPath,
                to: toPath,
                projectsRoot: projectsRoot,
                trashOldItems: false
            )
        } catch {
            XCTFail("修復權限後重試搬移應成功，卻拋出錯誤：\(error)")
        }

        XCTAssertEqual(try? Data(contentsOf: newJsonl), jsonlData)
        XCTAssertEqual(try? Data(contentsOf: newSubdir.appendingPathComponent("01_ok.txt")), okData)
        XCTAssertEqual(try? Data(contentsOf: newSubdir.appendingPathComponent("02_deny.txt")), denyData)
        XCTAssertFalse(fm.fileExists(atPath: oldJsonl.path))
        XCTAssertFalse(fm.fileExists(atPath: oldSubdir.path))
    }

    // MARK: - 8. 換工作資料夾關格前必須先儲存 CodeLab 未存修改，存檔失敗時中止搬移

    @MainActor
    func testH08_moveFolderSavesUnsavedCodeLabBeforeClosing() {
        // 案例 1：有未存 CodeLab 修改且存檔成功 → 必須先呼叫 saveCodeLab，成功後才 proceed
        do {
            var events: [String] = []
            MainWindowController.prepareMoveBeforeClose(
                hasUnsavedCodeLab: true,
                saveCodeLab: { done in
                    events.append("save")
                    done(true)
                },
                proceed: {
                    events.append("proceed")
                }
            )
            XCTAssertEqual(
                events,
                ["save", "proceed"],
                "換工作資料夾關格前若 CodeLab 有未存修改，必須先存檔再關閉格子搬移"
            )
        }

        // 案例 2：有未存 CodeLab 修改但存檔失敗／取消 → 必須中止，不得繼續關閉格子
        do {
            var events: [String] = []
            MainWindowController.prepareMoveBeforeClose(
                hasUnsavedCodeLab: true,
                saveCodeLab: { done in
                    events.append("save")
                    done(false)
                },
                proceed: {
                    events.append("proceed")
                }
            )
            XCTAssertEqual(
                events,
                ["save"],
                "CodeLab 存檔失敗或取消時，必須中止換工作資料夾，不得關閉格子丟棄未存程式碼"
            )
        }

        // 案例 3（非回歸）：沒有未存 CodeLab 修改 → 不需存檔，直接繼續搬移
        do {
            var events: [String] = []
            MainWindowController.prepareMoveBeforeClose(
                hasUnsavedCodeLab: false,
                saveCodeLab: { done in
                    events.append("save")
                    done(true)
                },
                proceed: {
                    events.append("proceed")
                }
            )
            XCTAssertEqual(
                events,
                ["proceed"],
                "CodeLab 沒有未存修改時應直接進行搬移，不需額外存檔"
            )
        }
    }
}
