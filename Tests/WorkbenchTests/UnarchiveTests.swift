import Foundation
import XCTest
@testable import Workbench

/// 自動封存可關閉（預設關），與 codenv-todo unarchive
final class UnarchiveTests: XCTestCase {
    private var savedAuto = false
    private var savedDays = 7

    override func setUp() {
        super.setUp()
        savedAuto = Prefs.shared.autoArchive
        savedDays = Prefs.shared.archiveDays
    }

    override func tearDown() {
        Prefs.shared.autoArchive = savedAuto
        Prefs.shared.archiveDays = savedDays
        super.tearDown()
    }

    private func makeStore(_ chats: [(title: String, daysAgo: Double, manual: Bool)]) throws -> Store {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("unarchive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let store = Store(directory: dir)
        let project = Project(name: "test", path: dir.path)
        store.projects = [project]
        store.conversations = chats.map { spec in
            var c = Conversation(projectID: project.id, title: spec.title)
            c.lastOpened = Date().addingTimeInterval(-spec.daysAgo * 86400)
            c.manualArchive = spec.manual ? true : nil
            c.archiveReadmeAt = Date() // 不觸發摘要檔案寫入
            return c
        }
        return store
    }

    private func short(_ c: Conversation) -> String { String(c.id.uuidString.prefix(8)).lowercased() }

    func testAutoArchiveOffKeepsOldChatsButNotManualOnes() throws {
        let store = try makeStore([("舊的", 90, false), ("手動收的", 1, true)])
        Prefs.shared.autoArchive = false
        Prefs.shared.archiveDays = 30

        XCTAssertFalse(store.isArchived(store.conversations[0]))
        XCTAssertTrue(store.isArchived(store.conversations[1]))
    }

    func testAutoArchiveOnStillArchivesOldChats() throws {
        let store = try makeStore([("舊的", 90, false)])
        Prefs.shared.autoArchive = true
        Prefs.shared.archiveDays = 30

        XCTAssertTrue(store.isArchived(store.conversations[0]))
    }

    func testUnarchiveByIDPrefixAndByName() throws {
        let store = try makeStore([("甲", 90, true), ("乙", 90, false)])
        Prefs.shared.autoArchive = true
        Prefs.shared.archiveDays = 30

        let byID = store.commanderUnarchive(target: short(store.conversations[0]))
        let byName = store.commanderUnarchive(target: "乙")

        for (reply, i) in [(byID, 0), (byName, 1)] {
            XCTAssertEqual(reply["ok"] as? Bool, true)
            XCTAssertEqual(reply["wasArchived"] as? Bool, true)
            XCTAssertNil(store.conversations[i].manualArchive)
            XCTAssertFalse(store.isArchived(store.conversations[i]))
        }
    }

    func testUnarchiveDuplicateNameFailsAndIDSucceeds() throws {
        let store = try makeStore([("同名", 90, true), ("同名", 90, true)])

        let reply = store.commanderUnarchive(target: "同名")

        XCTAssertEqual(reply["ok"] as? Bool, false)
        let error = reply["error"] as? String ?? ""
        XCTAssertTrue(error.contains(short(store.conversations[0])), error)
        XCTAssertTrue(error.contains(short(store.conversations[1])), error)
        XCTAssertEqual(store.conversations.filter { $0.manualArchive == true }.count, 2)

        let byID = store.commanderUnarchive(target: store.conversations[1].id.uuidString)
        XCTAssertEqual(byID["ok"] as? Bool, true)
        XCTAssertEqual(store.conversations[0].manualArchive, true)
        XCTAssertNil(store.conversations[1].manualArchive)
    }

    func testUnarchiveUnknownOrEmptyTargetFails() throws {
        let store = try makeStore([("甲", 1, true)])

        XCTAssertEqual(store.commanderUnarchive(target: "沒有這個")["ok"] as? Bool, false)
        XCTAssertEqual(store.commanderUnarchive(target: "  ")["ok"] as? Bool, false)
        XCTAssertEqual(store.conversations[0].manualArchive, true)
    }
}
