import Foundation
import XCTest
@testable import Workbench

/// 兩條交接路（App 右鍵／每日交接、codenv-todo handoff）帶的欄位要一致
final class HandoffFieldsTests: XCTestCase {
    /// 每一個存檔欄位都要歸到其中一類：新增欄位沒歸類，下面的測試就會失敗，逼人決定交接要不要帶
    private static let inherited: Set<String> = [
        "claudeAccountID", "claudeFallbackID", "fallbackWeekly", "fallbackFive", "fallbackDaily",
        "namedByCommander", "commanderMayRename", "permissionMode", "worktreePath", "worktreeBranch",
        "sandbox", "groupID", "mcp", "topic", "topicByCommander"]
    private static let decidedByCaller: Set<String> = ["id", "projectID", "title", "renamed", "model", "effort", "order", "bundle", "lastHandoffAt",
        "handoffFrom"]      // 收尾完成時才寫（completeHandoffFields），不是照抄舊的
    private static let notInherited: Set<String> = [
        "claudeSession", "maxTrip", "automaticMoves", "claudeAwaitingResume", "claudeHistoryExpected", "createdAt", "lastOpened",
        "terminal", "manualArchive", "archiveReadmeAt", "draft", "browser", "gadgetOf", "lastURLs",
        "commanderDispatches", "commanderDispatchSequence", "interruptedAt", "pendingModelMigrationNotice"]

    private struct Fixture { let store: Store; let chief: Conversation; let old: Conversation; let area: ConvGroup; let session: SessionLayout; let dir: URL }

    /// 指令列不能交接沙盒聊天室，所以預設不是沙盒
    private func makeFixture(sandbox: Bool = false) throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-fields-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = Store(directory: dir)
        let root = ConvGroup(name: "總指揮組"), area = ConvGroup(name: "施工區", parentID: root.id)
        store.groups = [root, area]
        let project = Project(name: "test", path: dir.path, groupID: root.id)
        store.projects = [project]
        var chief = Conversation(projectID: project.id, title: "總指揮")
        chief.groupID = root.id
        var old = Conversation(projectID: project.id, title: "區長")
        old.groupID = area.id
        old.model = "opus"
        old.archiveReadmeAt = Date()
        old.topic = "負責修資料保存"
        old.topicByCommander = true
        old.mcp = "lite"
        old.permissionMode = "default"
        old.sandbox = sandbox
        old.worktreePath = dir.appendingPathComponent("worktrees/fix").path
        old.worktreeBranch = "fix/demo"
        old.namedByCommander = true
        old.commanderMayRename = true
        old.claudeFallbackID = UUID()
        old.fallbackWeekly = true
        old.fallbackFive = false
        old.fallbackDaily = true
        store.conversations = [chief, old]
        let session = SessionLayout(name: "測試總指揮", windows: [], groups: [root.id], chief: chief.id)
        store.sessions = [session]
        store.groups[1].areaLeadID = old.id
        return Fixture(store: store, chief: chief, old: old, area: area, session: session, dir: dir)
    }

    private func values(_ c: Conversation) -> [String: String] {
        Dictionary(uniqueKeysWithValues: Mirror(reflecting: c).children.map { ($0.label ?? "?", String(describing: $0.value)) })
    }

    func testEveryConversationFieldHasAHandoffDecision() throws {
        let all = Set(values(Conversation(projectID: UUID(), title: "")).keys)
        XCTAssertEqual(all, Self.inherited.union(Self.decidedByCaller).union(Self.notInherited),
                       "Conversation 多了或少了欄位：先決定交接要不要帶（Store.inheritHandoffFields），再更新這裡的分類")
    }

    /// App 的右鍵交接與每日交接：MainWindow.startHandoff 用同一個函式
    func testAppHandoffCarriesSharedFields() throws {
        let fx = try makeFixture(sandbox: true)
        let new = fx.store.createConversation(in: fx.old.projectID)
        fx.store.inheritHandoffFields(from: fx.old, to: new.id)
        let got = values(try XCTUnwrap(fx.store.conversation(new.id))), want = values(fx.old)
        for key in Self.inherited.sorted() { XCTAssertEqual(got[key], want[key], key) }
        XCTAssertEqual(fx.store.workingDirectory(for: try XCTUnwrap(fx.store.conversation(new.id))), fx.old.worktreePath)
    }

    func testCommandLineHandoffCarriesSharedFields() throws {
        let fx = try makeFixture()
        let result = fx.store.commanderHandoffCreate(caller: fx.chief.id.uuidString, target: fx.old.title, name: "區長（交接中）", model: "sonnet",
                                                     permissionOverrides: Store.CommanderPermissionOverrides())
        let new = try XCTUnwrap(result.conversation, "\(result.reply)")
        let got = values(new), want = values(fx.old)
        for key in Self.inherited.sorted() { XCTAssertEqual(got[key], want[key], key) }
        XCTAssertEqual(new.model, "sonnet")
    }

    /// codenv-todo handoff 會在沙盒外讀整段對話寫摘要，所以沙盒聊天室從指令列交接要在第一步就拒絕
    func testCommandLineHandoffRefusesSandboxedChat() throws {
        let fx = try makeFixture(sandbox: true)
        let count = fx.store.conversations.count
        let info = fx.store.commanderHandoffInfo(caller: fx.chief.id.uuidString, target: fx.old.title)
        XCTAssertEqual(info["ok"] as? Bool, false, "拿不到資訊，摘要就不會開始寫：\(info)")
        XCTAssertNil(info["transcript"], "不能把對話紀錄的位置交出去")
        XCTAssertTrue((info["error"] as? String)?.contains("右鍵") == true, "要說改在哪裡做：\(info)")
        let byID = fx.store.commanderHandoffInfo(caller: fx.chief.id.uuidString, target: fx.old.id.uuidString)
        XCTAssertEqual(byID["ok"] as? Bool, false)
        fx.store.setSandbox(fx.old.id, false)
        XCTAssertEqual(fx.store.commanderHandoffInfo(caller: fx.chief.id.uuidString, target: fx.old.title)["ok"] as? Bool, false, "沙盒關掉了，前面的內容還是沙盒裡的")
        fx.store.setSandbox(fx.old.id, true)
        let created = fx.store.commanderHandoffCreate(caller: fx.chief.id.uuidString, target: fx.old.title, name: "交接中", model: "sonnet")
        XCTAssertEqual(created.reply["ok"] as? Bool, false)
        XCTAssertNil(created.conversation)
        XCTAssertEqual(fx.store.conversations.count, count)
    }

    /// 更新前就建好、還在等收尾的沙盒交接照樣收得了尾，而且仍是沙盒
    func testSandboxedChatStaysSandboxedAfterCommandLineHandoffFinishes() throws {
        let fx = try makeFixture(sandbox: true)
        let new = fx.store.createConversation(in: fx.old.projectID)
        fx.store.rename(new.id, to: "交接中", byUser: true)
        fx.store.inheritHandoffFields(from: fx.old, to: new.id)
        let done = fx.store.commanderFinishHandoff(caller: fx.chief.id.uuidString, oldID: fx.old.id.uuidString, newID: new.id.uuidString)
        XCTAssertEqual(done["ok"] as? Bool, true, "\(done)")
        let final = try XCTUnwrap(fx.store.conversation(new.id))
        XCTAssertEqual(final.title, "區長")
        XCTAssertEqual(final.sandbox, true)
        XCTAssertTrue(fx.store.saveNow())
        XCTAssertEqual(Store(directory: fx.dir).conversation(new.id)?.sandbox, true, "重開後仍是沙盒")
    }

    func testAppHandoffTransfersAreaLead() throws {
        let fx = try makeFixture()
        let new = fx.store.createConversation(in: fx.old.projectID)
        fx.store.inheritHandoffFields(from: fx.old, to: new.id)
        fx.store.transferAreaLead(from: fx.old.id, to: new.id)
        fx.store.setArchived(fx.old.id, true)
        XCTAssertEqual(fx.store.activeAreaLead(for: fx.area, in: fx.session)?.id, new.id, "舊的封存後，這一區不能變成沒有區長")
    }

    func testAreaLeadIsNotGivenToNonClaudeOrArchivedChat() throws {
        let fx = try makeFixture()
        for change in [{ (c: inout Conversation) in c.model = "codex:gpt" }, { (c: inout Conversation) in c.manualArchive = true }] {
            var new = Conversation(projectID: fx.old.projectID, title: "接手")
            new.groupID = fx.area.id
            change(&new)
            fx.store.conversations.append(new)
            fx.store.transferAreaLead(from: fx.old.id, to: new.id)
            XCTAssertEqual(fx.store.group(fx.area.id)?.areaLeadID, fx.old.id)
        }
    }

    // MARK: - 合併預檢：只有交接的新舊兩間不算重複

    func testMergeCheckIgnoresOnlyTheHandoffPair() throws {
        let fx = try makeFixture()
        func owners() -> [UUID] { fx.store.worktreeOwners(branch: "fix/demo", in: fx.session).map(\.id) }
        XCTAssertEqual(owners(), [fx.old.id])
        // 正常收尾才放行；交接中兩間都還在活動，仍要擋
        let new = try XCTUnwrap(fx.store.commanderHandoffCreate(caller: fx.chief.id.uuidString, target: fx.old.title, name: "交接中", model: "sonnet").conversation)
        XCTAssertEqual(Set(owners()), [fx.old.id, new.id])
        XCTAssertEqual(fx.store.commanderFinishHandoff(caller: fx.chief.id.uuidString, oldID: fx.old.id.uuidString, newID: new.id.uuidString)["ok"] as? Bool, true)
        XCTAssertEqual(owners(), [new.id])
        // 重開 codenv 之後也認得
        XCTAssertTrue(fx.store.saveNow())
        let reopened = Store(directory: fx.dir)
        XCTAssertEqual(reopened.worktreeOwners(branch: "fix/demo", in: fx.session).map(\.id), [new.id])
    }

    /// 指令列交接放棄了：新的封存、舊的繼續用。不能反過來把舊的當成被接手
    func testAbandonedHandoffIsNotTreatedAsPair() throws {
        let fx = try makeFixture()
        func owners() -> Set<UUID> { Set(fx.store.worktreeOwners(branch: "fix/demo", in: fx.session).map(\.id)) }
        let new = try XCTUnwrap(fx.store.commanderHandoffCreate(caller: fx.chief.id.uuidString, target: fx.old.title, name: "交接中", model: "sonnet").conversation)
        let i = try XCTUnwrap(fx.store.conversations.firstIndex { $0.id == new.id })
        fx.store.conversations[i].archiveReadmeAt = Date()
        fx.store.setArchived(new.id, true)
        XCTAssertEqual(owners(), [fx.old.id, new.id], "新的封存、舊的還在活動")
        // 之後又反過來：放棄過的那次不能殘留成放行的理由
        fx.store.setArchived(new.id, false)
        fx.store.setArchived(fx.old.id, true)
        XCTAssertEqual(owners(), [fx.old.id, new.id])
    }

    func testMergeCheckStillBlocksOtherChatsOnTheSameWorktree() throws {
        let fx = try makeFixture()
        var other = Conversation(projectID: fx.old.projectID, title: "另一間")
        other.groupID = fx.area.id
        other.worktreePath = fx.old.worktreePath
        other.worktreeBranch = fx.old.worktreeBranch
        fx.store.conversations.append(other)
        func count() -> Int { fx.store.worktreeOwners(branch: "fix/demo", in: fx.session).count }
        XCTAssertEqual(count(), 2, "同一個資料夾、兩間都在活動，仍要擋")
        // 其中一間交接完了，跟另一間還是兩間
        let new = try XCTUnwrap(fx.store.commanderHandoffCreate(caller: fx.chief.id.uuidString, target: fx.old.title, name: "交接中", model: "sonnet").conversation)
        XCTAssertEqual(fx.store.commanderFinishHandoff(caller: fx.chief.id.uuidString, oldID: fx.old.id.uuidString, newID: new.id.uuidString)["ok"] as? Bool, true)
        XCTAssertEqual(count(), 2)
        // 不是交接關係的封存聊天室也照舊算
        let i = try XCTUnwrap(fx.store.conversations.firstIndex { $0.id == other.id })
        fx.store.conversations[i].manualArchive = true
        XCTAssertEqual(count(), 2)
    }

    private func handOff(_ fx: Fixture, _ target: String) throws -> UUID {
        let old = try XCTUnwrap(fx.store.conversations.first { $0.title == target && !fx.store.isArchived($0) })
        let new = try XCTUnwrap(fx.store.commanderHandoffCreate(caller: fx.chief.id.uuidString, target: target, name: "交接中", model: "sonnet").conversation)
        XCTAssertNil(new.handoffFrom, "還沒收尾不算交接關係")
        XCTAssertEqual(fx.store.commanderFinishHandoff(caller: fx.chief.id.uuidString, oldID: old.id.uuidString, newID: new.id.uuidString)["ok"] as? Bool, true)
        return new.id
    }

    /// 認「由誰交接而來」，不看名稱：改名、連續交接、重開都要認得
    func testMergeCheckFollowsRecordedHandoffNotTitles() throws {
        let fx = try makeFixture()
        func owners(_ s: Store) -> [UUID] { s.worktreeOwners(branch: "fix/demo", in: fx.session).map(\.id) }
        let second = try handOff(fx, "區長")
        XCTAssertEqual(fx.store.conversation(second)?.handoffFrom, fx.old.id)
        fx.store.rename(second, to: "資料保存第二手", byUser: true)
        XCTAssertEqual(owners(fx.store), [second], "接手後改名，仍是同一個交接")
        fx.store.rename(fx.old.id, to: "舊的也改名", byUser: true)
        let third = try handOff(fx, "資料保存第二手")
        XCTAssertEqual(owners(fx.store), [third], "連續交接兩次，只剩最後一手")
        XCTAssertTrue(fx.store.saveNow())
        XCTAssertEqual(owners(Store(directory: fx.dir)), [third])
    }

    /// App 的收尾也要記；沒有收尾的不記
    func testAppHandoffRecordsPredecessorWhenFinished() throws {
        let fx = try makeFixture()
        func owners() -> Set<UUID> { Set(fx.store.worktreeOwners(branch: "fix/demo", in: fx.session).map(\.id)) }
        let new = fx.store.createConversation(in: fx.old.projectID)
        fx.store.rename(new.id, to: fx.old.title, byUser: true)
        fx.store.inheritHandoffFields(from: fx.old, to: new.id)
        XCTAssertNil(fx.store.conversation(new.id)?.handoffFrom)
        fx.store.setArchived(fx.old.id, true)
        XCTAssertEqual(owners(), [fx.old.id, new.id], "只是封存舊的，還沒收尾")
        fx.store.completeHandoffFields(from: fx.old.id, to: new.id)
        XCTAssertEqual(fx.store.conversation(new.id)?.handoffFrom, fx.old.id)
        XCTAssertEqual(owners(), [new.id])
    }

    /// 剛好同名、共用同一個 worktree 的封存聊天室不是交接關係，合併預檢要擋
    func testMergeCheckBlocksUnrelatedArchivedChatWithSameName() throws {
        let fx = try makeFixture()
        var other = Conversation(projectID: fx.old.projectID, title: "20261220_區長")
        other.groupID = fx.area.id
        other.worktreePath = fx.old.worktreePath
        other.worktreeBranch = fx.old.worktreeBranch
        other.manualArchive = true
        fx.store.conversations.append(other)
        XCTAssertEqual(Set(fx.store.worktreeOwners(branch: "fix/demo", in: fx.session).map(\.id)), [fx.old.id, other.id])
    }

    /// 舊版的存檔沒有這一欄：讀得回來，當成沒有交接關係
    func testOldStateWithoutPredecessorStillLoads() throws {
        let data = try JSONEncoder().encode(Conversation(projectID: UUID(), title: "舊的"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("handoffFrom"), "沒有交接過就不多寫一欄")
        XCTAssertNil(try JSONDecoder().decode(Conversation.self, from: data).handoffFrom)
    }

    // MARK: - 指令列收尾：真的存好才算完成

    /// 存檔失敗要回錯誤；磁碟恢復後重跑同一個指令要能接著完成，不能因為記憶體裡舊的已經封存就卡住
    func testCommandLineFinishReportsSaveFailureAndCanBeRetried() throws {
        let fx = try makeFixture()
        let new = try XCTUnwrap(fx.store.commanderHandoffCreate(caller: fx.chief.id.uuidString, target: fx.old.title, name: "交接中", model: "sonnet").conversation)
        XCTAssertTrue(fx.store.saveNow())
        func finish() -> [String: Any] { fx.store.commanderFinishHandoff(caller: fx.chief.id.uuidString, oldID: fx.old.id.uuidString, newID: new.id.uuidString) }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: fx.dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fx.dir.path) }
        for _ in 0..<2 {
            let failed = finish()
            XCTAssertEqual(failed["ok"] as? Bool, false, "沒存進去就不能說完成：\(failed)")
            XCTAssertTrue((failed["error"] as? String)?.contains("handoff-finish") == true, "要說怎麼接著做：\(failed)")
        }
        XCTAssertNotEqual(Store(directory: fx.dir).conversation(fx.old.id)?.manualArchive, true, "測試前提：磁碟上還沒收尾")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fx.dir.path)
        fx.store.status[new.id] = .working      // 新的已經開始做事也不影響補存
        let done = finish()
        XCTAssertEqual(done["ok"] as? Bool, true, "\(done)")
        XCTAssertEqual(done["new"] as? String, "區長")
        let reopened = Store(directory: fx.dir)
        XCTAssertEqual(reopened.conversation(fx.old.id)?.manualArchive, true)
        XCTAssertEqual(reopened.conversation(new.id)?.title, "區長")
        XCTAssertEqual(reopened.conversation(new.id)?.handoffFrom, fx.old.id)
        XCTAssertEqual(reopened.groups.first { $0.id == fx.area.id }?.areaLeadID, new.id)
    }

    /// 存檔失敗後直接關掉重開：記憶體的改動沒了，照原本的紀錄重跑要從頭完成
    func testCommandLineFinishWorksAfterRestartFollowingFailure() throws {
        let fx = try makeFixture()
        let new = try XCTUnwrap(fx.store.commanderHandoffCreate(caller: fx.chief.id.uuidString, target: fx.old.title, name: "交接中", model: "sonnet").conversation)
        XCTAssertTrue(fx.store.saveNow())
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: fx.dir.path)
        _ = fx.store.commanderFinishHandoff(caller: fx.chief.id.uuidString, oldID: fx.old.id.uuidString, newID: new.id.uuidString)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fx.dir.path)
        let reopened = Store(directory: fx.dir)
        let done = reopened.commanderFinishHandoff(caller: fx.chief.id.uuidString, oldID: fx.old.id.uuidString, newID: new.id.uuidString)
        XCTAssertEqual(done["ok"] as? Bool, true, "\(done)")
        XCTAssertEqual(Store(directory: fx.dir).conversation(new.id)?.title, "區長")
    }

    func testCommandLineHandoffInfoPointsAtWorktreeTranscript() throws {
        let fx = try makeFixture()
        let info = fx.store.commanderHandoffInfo(caller: fx.chief.id.uuidString, target: fx.old.title)
        let path = try XCTUnwrap(fx.old.worktreePath)
        XCTAssertEqual(info["transcript"] as? String, Store.claudeTranscript(fx.old.claudeSession, path: path).path)
        XCTAssertEqual(info["dir"] as? String, path)
    }
}
