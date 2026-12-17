import Foundation
import XCTest
@testable import Workbench

/// codenv-todo archive --quiet：只限總指揮、只認完整 id、不產生摘要
final class ArchiveQuietTests: XCTestCase {
    private struct Fixture {
        let store: Store
        let chief: Conversation
        let areaLead: Conversation
        let member: Conversation
        let otherChief: Conversation
        let otherChat: Conversation
        let onScreen: Conversation
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-quiet-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let store = Store(directory: dir)
        let rootA = ConvGroup(name: "甲總指揮組")
        var areaA = ConvGroup(name: "施工區", parentID: rootA.id)
        let rootB = ConvGroup(name: "乙總指揮組")
        let project = Project(name: "test", path: dir.path, groupID: rootA.id)
        store.projects = [project]

        func chat(_ title: String, _ group: UUID) -> Conversation {
            var c = Conversation(projectID: project.id, title: title)
            c.groupID = group
            return c
        }
        let chief = chat("甲總指揮", rootA.id)
        let areaLead = chat("區長", areaA.id)
        let member = chat("一般聊天室", areaA.id)
        let otherChief = chat("乙總指揮", rootB.id)
        let otherChat = chat("乙的舊聊天室", rootB.id)
        let onScreen = chat("擺在畫面上的", rootB.id)
        areaA.areaLeadID = areaLead.id

        store.groups = [rootA, areaA, rootB]
        store.conversations = [chief, areaLead, member, otherChief, otherChat, onScreen]
        let window = WindowLayout(name: "w", root: .leaf(onScreen.id))
        store.sessions = [
            SessionLayout(name: "甲", windows: [], groups: [rootA.id], chief: chief.id),
            SessionLayout(name: "乙", windows: [window], groups: [rootB.id], chief: otherChief.id),
        ]
        store.archivedAtLaunch = []
        return Fixture(store: store, chief: chief, areaLead: areaLead, member: member,
                       otherChief: otherChief, otherChat: otherChat, onScreen: onScreen)
    }

    private func quiet(_ f: Fixture, caller: Conversation, _ target: String) -> [String: Any] {
        f.store.commanderArchiveQuiet(caller: caller.id.uuidString, id: target)
    }

    func testAreaLeadAndOrdinaryChatAreRejected() throws {
        let f = try makeFixture()
        for caller in [f.areaLead, f.member] {
            let reply = quiet(f, caller: caller, f.otherChat.id.uuidString)
            XCTAssertEqual(reply["ok"] as? Bool, false, caller.title)
            XCTAssertTrue((reply["error"] as? String ?? "").contains("只有總指揮"), caller.title)
        }
        XCTAssertEqual(f.store.commanderArchiveQuiet(caller: nil, id: f.otherChat.id.uuidString)["ok"] as? Bool, false)
        XCTAssertNil(f.store.conversation(f.otherChat.id)?.manualArchive)
    }

    func testChiefArchivesOtherTeamWithoutSummaryAndUnarchiveRestores() throws {
        let f = try makeFixture()
        let reply = quiet(f, caller: f.chief, f.otherChat.id.uuidString)

        XCTAssertEqual(reply["ok"] as? Bool, true, "\(reply)")
        XCTAssertEqual(f.store.conversation(f.otherChat.id)?.manualArchive, true)
        XCTAssertNil(f.store.conversation(f.otherChat.id)?.archiveReadmeAt)
        XCTAssertEqual(f.store.archivedAtLaunch?.contains(f.otherChat.id), true, "沒記進去的話 refreshActivity 會事後補摘要")
        XCTAssertEqual(f.store.conversations.count, 6)

        XCTAssertEqual(f.store.commanderUnarchive(target: f.otherChat.id.uuidString)["ok"] as? Bool, true)
        XCTAssertNil(f.store.conversation(f.otherChat.id)?.manualArchive)
    }

    func testSandboxChatCannotUseArchiveQuiet() {
        let server = BrowserServer.shared
        var reply: [String: Any] = [:]
        server.handleRequestForTest(["cmd": "archive_quiet", "conv": UUID().uuidString, "target": UUID().uuidString], scoped: true) { reply = $0 }
        XCTAssertEqual(reply["ok"] as? Bool, false)
        XCTAssertTrue((reply["error"] as? String ?? "").contains("沙盒"), "\(reply)")
    }

    func testRefusesNameChiefsWorkingAndOnScreen() throws {
        let f = try makeFixture()
        f.store.status[f.otherChat.id] = .working

        for target in [f.otherChat.title,
                       String(f.otherChat.id.uuidString.prefix(8)),
                       f.chief.id.uuidString,
                       f.otherChief.id.uuidString,
                       f.otherChat.id.uuidString,
                       f.onScreen.id.uuidString] {
            XCTAssertEqual(quiet(f, caller: f.chief, target)["ok"] as? Bool, false, target)
        }
        XCTAssertFalse(f.store.conversations.contains { $0.manualArchive == true })
    }
}
