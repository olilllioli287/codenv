import Foundation
import XCTest
@testable import Workbench

final class OldAFixTests: XCTestCase {
    func testAreaCallerNeedsEightCharsAndUniqueMatch() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("old-a-area-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let store = Store(directory: dir)
        let root = ConvGroup(name: "總指揮組")
        store.groups = [root]
        let project = Project(name: "test", path: dir.path, groupID: root.id)
        store.projects = [project]
        let chief = Conversation(id: try XCTUnwrap(UUID(uuidString: "ABCDEF12-0000-0000-0000-000000000001")),
                                 projectID: project.id, title: "總指揮", groupID: root.id)
        let twin = Conversation(id: try XCTUnwrap(UUID(uuidString: "ABCDEF12-0000-0000-0000-000000000002")),
                                projectID: project.id, title: "同前綴", groupID: root.id)
        store.conversations = [chief, twin]
        store.sessions = [SessionLayout(name: "測試總指揮", windows: [], groups: [root.id], chief: chief.id)]

        func found(_ caller: String) -> Bool {
            store.commanderAreaList(conversation: caller, name: nil, running: { _ in false })["ok"] as? Bool == true
        }
        XCTAssertTrue(found(chief.id.uuidString))
        XCTAssertFalse(found("a"), "短於 8 碼不可認人")
        XCTAssertFalse(found("abcdef1"), "短於 8 碼不可認人")
        XCTAssertFalse(found("abcdef12"), "前綴配到兩段不可認人")
        store.conversations = [chief]
        XCTAssertTrue(found("abcdef12"), "8 碼且唯一要認得")
        XCTAssertFalse(found("abcdef1"), "唯一但短於 8 碼仍不可認人")
    }

    func testQuoteKeyAlertDescribesQuoteNotFile() throws {
        let text = KeyGuard.quoteAlertText()
        XCTAssertTrue(text.title.contains("引用"), text.title)
        XCTAssertTrue(text.body.contains("引用"), text.body)
        XCTAssertFalse(text.title.contains("檔案"), text.title)
        XCTAssertFalse(text.body.contains("檔案"), text.body)

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Resources/i18n/en.json"))
        let en = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertNotNil(en[text.title])
        XCTAssertNotNil(en[text.body])
    }
}
